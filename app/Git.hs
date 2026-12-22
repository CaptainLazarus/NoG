module Git (discoverGit, convert) where

import Control.Monad (foldM, forM_, forM, unless, when, void)
import qualified Data.ByteString.Char8 as B
import Data.List (isPrefixOf, sort)
import qualified Data.Map.Strict as M
import Data.IORef
import Data.Maybe (catMaybes)
import qualified Data.Text as T
import qualified Data.Text.Encoding as UTF
import Data.Time (getCurrentTime)
import Data.Time.Clock.POSIX (posixSecondsToUTCTime, utcTimeToPOSIXSeconds)
import NoG hiding (name)
import NoG.Git
import NoG.Workspace
import Paths (absolute, fresh)
import System.Directory
import System.Environment (getEnvironment)
import System.Exit (ExitCode(..))
import System.FilePath
import System.IO
import qualified System.Posix.Files as P
import System.IO.Error (catchIOError, isDoesNotExistError)
import System.Process
import Text.Read (readMaybe)

-- Do not inherit GIT_DIR, index overrides, tracing or other repository state.
command :: FilePath -> [String] -> IO CreateProcess
command dir args = do
  vars <- filter (not . isPrefixOf "GIT_" . fst) <$> getEnvironment
  let opts = ["--no-optional-locks","--no-replace-objects","-c","core.fsmonitor=false",
              "-c","core.hooksPath=/dev/null","-c","gc.auto=0","-c","maintenance.auto=false"]
  pure (proc "git" (opts ++ args)) { cwd = Just dir, std_in = NoStream, std_out = CreatePipe,
    env = Just ([("GIT_CONFIG_NOSYSTEM","1"),("GIT_CONFIG_GLOBAL","/dev/null"),
                 ("GIT_NO_LAZY_FETCH","1"),("GIT_TERMINAL_PROMPT","0")] ++ vars) }

git :: FilePath -> [String] -> IO B.ByteString
git dir args = do
  cmd <- command dir args
  withCreateProcess cmd $ \_ output _ ph -> do
    out <- maybe (fail "Missing Git output pipe") pure output
    bytes <- B.hGetContents out
    code <- waitForProcess ph
    unless (code == ExitSuccess) (fail ("Git " ++ head args ++ " failed in " ++ dir))
    pure bytes

decode :: B.ByteString -> IO String
decode = either (const (fail "Git names and messages must use UTF-8")) (pure . T.unpack) . UTF.decodeUtf8'

encode :: String -> B.ByteString
encode = UTF.encodeUtf8 . T.pack

line :: FilePath -> [String] -> IO String
line dir args = takeWhile (/= '\n') <$> (git dir args >>= decode)

findRepos :: Bool -> FilePath -> IO [FilePath]
findRepos recursive src = do
  entries <- sort <$> listDirectory src
  let found = ".git" `elem` entries
  when found $ do
    link <- pathIsSymbolicLink (src </> ".git")
    when link (fail ("Symlinked metadata at " ++ src))
  nested <- if not recursive then pure [] else fmap concat $ forM entries $ \entry -> do
    let path = src </> entry
    link <- pathIsSymbolicLink path
    directory <- doesDirectoryExist path
    if entry `elem` [".git",".nog"] || link || not directory then pure [] else findRepos True path
  pure ([src | found] ++ nested)

localRefs :: FilePath -> IO [(String,String)]
localRefs dir = do
  output <- git dir ["for-each-ref","--format=%(refname:strip=2) %(objectname)","refs/heads"] >>= decode
  forM (lines output) $ \entry -> case words entry of
    [b,h] -> pure (b,h)
    _ -> fail "Invalid Git branch"

type Edits = [(FilePath,Maybe String)]

-- Calling git status can execute a repository's clean filters. Compare the
-- index with HEAD and read ordinary working files directly instead.
inspect :: FilePath -> IO (Branch,[(Branch,String)],Bool,Edits)
inspect dir = do
  heads <- localRefs dir
  b <- if null heads then pure "unborn" else line dir ["rev-parse","--abbrev-ref","HEAD"]
  count <- line dir ["rev-list","--count","--branches"]
  entries <- if null heads then pure [] else treeEntries dir "HEAD"
  index <- git dir ["ls-files","--stage","-z"]
  let expected = B.concat [B.pack (mode ++ " " ++ oid ++ " 0\t") <> encode f <> B.singleton '\0'
                          | (mode,oid,f) <- entries]
      staged = expected /= index
  edits <- fmap catMaybes $ forM entries $ \(mode,oid,f) ->
    if mode /= "100644" then pure Nothing else do
      when (isAbsolute f || any (`elem` [".","..",".git",".nog"]) (splitDirectories f))
        (fail ("Unsafe Git path " ++ f))
      path <- absolute (dir </> f)
      file <- catchIOError (Just <$> P.getSymbolicLinkStatus path) $ \e ->
        if isDoesNotExistError e then pure Nothing else ioError e
      case file of
        Nothing -> pure (Just (f,Nothing))
        Just st -> do
          unless (P.isRegularFile st && P.fileMode st `P.intersectFileModes` 0o111 == 0)
            (fail ("Unsupported working file " ++ path))
          original <- git dir ["cat-file","blob",oid]
          value <- B.readFile path
          pure (if value == original then Nothing else Just (f,Just (B.unpack value)))
  extras <- git dir ["ls-files","--others","--exclude-standard","--directory","-z"]
  putStrLn (dir ++ "  [" ++ b ++ "]  " ++ count ++ " commits, branches " ++
    unwords (map fst heads) ++ (if staged then " (index differs from HEAD)" else "") ++
    (if null edits then "" else " (pending edits: " ++ show (length edits) ++ ")") ++
    (if B.null extras then "" else " (untracked paths excluded)"))
  pure (b,heads,staged,edits)

discoverGit :: FilePath -> IO ()
discoverGit path = do
  dirs <- absolute path >>= findRepos True
  mapM_ inspect dirs
  putStrLn ("Git repositories found: " ++ show (length dirs))

-- Use NUL-delimited paths and raw blobs, independent of checkout filters.
treeEntries :: FilePath -> String -> IO [(String,String,FilePath)]
treeEntries dir h = do
  listing <- git dir ["ls-tree","-rz",h]
  forM (filter (not . B.null) (B.split '\0' listing)) $ \entry -> do
    let (metadata,rest) = B.break (== '\t') entry
    file <- decode (B.drop 1 rest)
    case words (B.unpack metadata) of
      [mode,_,oid] -> pure (mode,oid,file)
      _ -> fail ("Invalid tree in " ++ h)

type BlobCache = IORef (M.Map String String)

readTree :: BlobCache -> FilePath -> String -> IO (M.Map FilePath String)
readTree cache dir h = do
  entries <- treeEntries dir h
  fmap M.fromList $ forM entries $ \(mode,oid,file) -> do
    unless (mode == "100644") (fail ("Unsupported Git mode " ++ mode ++ " at " ++ (dir </> file) ++ " in " ++ h))
    cached <- M.lookup oid <$> readIORef cache
    content <- case cached of
      Just bytes -> pure bytes
      Nothing -> do
        bytes <- B.unpack <$> git dir ["cat-file","blob",oid]
        modifyIORef' cache (M.insert oid bytes)
        pure bytes
    pure (file,content)

readRevision :: BlobCache -> FilePath -> String -> IO Revision
readRevision cache dir h = do
  raw <- git dir ["show","-s","--no-notes","--no-show-signature","--format=format:%P%x00%an <%ae>%x00%at%x00%B",h]
  fields <- mapM decode (B.split '\0' raw)
  case fields of
    [ps,who,seconds,msg] | Just t <- readMaybe seconds ->
      Revision h (words ps) who (posixSecondsToUTCTime (fromInteger t)) msg <$> readTree cache dir h
    _ -> fail ("Invalid commit " ++ h)

readSource :: FilePath -> ProjectId -> FilePath -> IO (Source,Edits)
readSource src rootId dir = do
  (b,heads,staged,edits) <- inspect dir
  when staged (fail ("NoG cannot represent a separate staging area in " ++ dir))
  unless (b `elem` map fst heads) (fail ("A checked-out local branch with commits is required in " ++ dir))
  shallow <- line dir ["rev-parse","--is-shallow-repository"]
  when (shallow == "true") (fail "Shallow history cannot be imported")
  hashes <- lines <$> (git dir ["rev-list","--reverse","--topo-order","--branches"] >>= decode)
  cache <- newIORef M.empty
  revisions <- mapM (readRevision cache dir) hashes
  p <- if dir == src then pure rootId else fresh
  pure (Source p (if dir == src then "" else makeRelative src dir) b heads revisions,edits)

convert :: Bool -> FilePath -> [String] -> IO ()
convert importing path args = do
  src <- absolute path
  let parse dry recursive output [] = pure (dry,recursive,output)
      parse False rec out ("--dry-run":xs) = parse True rec out xs
      parse dry False out ("--recursive":xs) | importing = parse dry True out xs
      parse dry rec Nothing ("--output":out:xs) = parse dry rec (Just out) xs
      parse _ _ _ _ = fail "Expected --dry-run or --output NEW_DIRECTORY"
  (dry,recursive,output) <- parse False False Nothing args
  when (not dry && output == Nothing) (fail "Specify --output NEW_DIRECTORY or --dry-run")
  dest <- mapM absolute output
  forM_ dest $ \out -> do
    exists <- doesPathExist out
    when (exists || not (isAbsolute (makeRelative src out)) ||
          any (`elem` [".git",".nog"]) (splitDirectories out))
      (fail "Choose a new destination outside the source and metadata directories")
    ok <- doesDirectoryExist (takeDirectory out)
    unless ok (fail "Destination parent must exist")
  let finish action = case dest of
        Just out | not dry -> publishCopy out action >> putStrLn ("Created " ++ out)
        _ -> putStrLn "Dry run complete. No files written."
  if importing then do
    dirs <- findRepos recursive src
    when (null dirs) (fail "No Git repositories found. Try --recursive on a parent directory.")
    ns <- fresh
    top <- fresh
    now <- getCurrentTime
    inputs <- mapM (readSource src top) dirs
    let sources = map fst inputs
        edits = [(p,f,v) | (Source p _ _ _ _,changes) <- inputs, (f,v) <- changes]
        applyEdits initial = foldM (\acc (p,f,v) -> editFile p f v acc) initial edits
    r <- either fail pure (assemble ns top (takeFileName src) now sources)
    pending <- either fail pure (applyEdits r)
    putStrLn ("Importing history and tracked files from " ++ show (length dirs) ++ " Git repositories. Untracked and ignored files stay in the source.")
    finish $ \out -> do
      importCopy r (zip dirs sources) out
      unless (null edits) (void (updateWorkspace out applyEdits >>= either fail pure))
      checked <- inspectWorkspace out >>= either fail pure
      unless (checked == pending) (fail "Imported state or files failed verification")
  else do
    r <- inspectWorkspace src >>= either fail pure
    exportGit r finish

importCopy :: Repo -> [(FilePath,Source)] -> FilePath -> IO ()
importCopy r inputs out = do
  _ <- exportWorkspace out r >>= either fail pure
  let meta = out </> ".nog/git"
  createDirectory meta
  let provenance = [(p,h) | (_,Source p _ _ _ revs) <- inputs, Revision h _ _ _ _ _ <- revs]
  writeFile (meta </> "commits") (unlines [show (n,p,h) | (n,(p,h)) <- zip [1::Int ..] provenance])
  forM_ inputs $ \(dir,Source p rel b heads _) -> do
    let bundle = meta </> p <.> "bundle"
    void (git dir ["bundle","create",bundle,"HEAD","--branches","--tags"])
    saved <- git dir ["bundle","list-heads",bundle] >>= decode
    current <- localRefs dir
    let recordedRefs = lines saved
    unless (current == heads && lookup b heads == lookup "HEAD" [(key,val) | row <- recordedRefs, [val,key] <- [words row]] &&
            all (\(name,h) -> (h ++ " refs/heads/" ++ name) `elem` recordedRefs) heads)
      (fail "Git refs changed during conversion")
    writeFile (meta </> p <.> "source") (show (dir,rel,b,heads) ++ "\n")

exportGit :: Repo -> ((FilePath -> IO ()) -> IO ()) -> IO ()
exportGit r finish = do
  unless (working r == tree (base r) && not (detached r))
    (fail "Select a branch and commit pending changes before export")
  let b = active r (root r)
      refs = [(name',f) | ((p,name'),f) <- M.toList (branches r), p == root r]
      match f = case [k | k <- M.elems (tips f), recorded (graph r M.! k) == f] of
        k:_ -> pure k
        [] -> fail "Mixed branch frame cannot be represented by a single Git commit"
  unless (lookup b refs == Just (base r)) (fail "Resume inheritance before exporting a mixed checkout")
  heads <- forM refs $ \(branchName,f) -> do
    void (git "/" ["check-ref-format","refs/heads/" ++ branchName])
    k <- match f
    pure (branchName,k)
  let order = ordered r
      marks = M.fromList (zip order [1::Int ..])
      mark k = ":" ++ show (marks M.! k)
      ref k = "refs/nog/commits/" ++ show (marks M.! k)
  putStrLn ("Exporting " ++ show (length order) ++ " commits and root branches " ++ unwords (map fst heads))
  finish $ \out -> do
    createDirectory out
    void (git out ["init","--quiet","--template=","--initial-branch=" ++ b])
    cmd <- command out ["fast-import","--quiet","--date-format=raw-permissive"]
    withCreateProcess cmd { std_in = CreatePipe, std_out = NoStream } $ \input _ _ ph -> do
      h <- maybe (fail "Missing Git input pipe") pure input
      let send = B.hPutStrLn h . encode
          block bytes = send ("data " ++ show (B.length bytes)) >> B.hPutStrLn h bytes
      forM_ order $ \k -> do
        let c = graph r M.! k
            who = author c
            identity = if '>' `elem` who then who else who ++ " <nog@localhost>"
        when (any (`elem` "\r\n\0") identity) (fail "Invalid Git author")
        send ("commit " ++ ref k)
        send ("mark " ++ mark k)
        send ("committer " ++ identity ++ " " ++ show (floor (utcTimeToPOSIXSeconds (timestamp c)) :: Integer) ++ " +0000")
        block (encode (message c))
        forM_ (zip ("from ":repeat "merge ") (parents r k)) $ \(prefix,parentId) -> send (prefix ++ mark parentId)
        send "deleteall"
        forM_ (M.toList (filesystem (tree (recorded c)))) $ \(file,contents) -> do
          send ("M 100644 inline \"" ++ concatMap escape file ++ "\"")
          block (B.pack contents)
        send ""
      forM_ heads $ \(name',k) -> do
        send ("reset refs/heads/" ++ name')
        send ("from " ++ mark k)
        send ""
      send "done"
      hClose h
      code <- waitForProcess ph
      unless (code == ExitSuccess) (fail "Git import stream rejected")
    hashes <- M.fromList <$> mapM (\k -> (,) k <$> line out ["rev-parse",ref k]) order
    cache <- newIORef M.empty
    forM_ order $ \k -> do
      let oid = hashes M.! k
      paths <- readTree cache out oid
      ps <- words <$> line out ["show","-s","--format=%P",oid]
      unless (paths == filesystem (tree (recorded (graph r M.! k))) && ps == map (hashes M.!) (parents r k))
        (fail ("Export verification failed for " ++ show k))
    void (git out ["read-tree","--reset","-u","HEAD"])
    forM_ (M.toList (filesystem (working r))) $ \(path,bytes) -> do
      value <- B.readFile (out </> path)
      unless (value == B.pack bytes) (fail ("Git checkout changed bytes at " ++ path))
    void (git out ["fsck","--full","--no-dangling"])
    writeFile (out </> ".git/nog-commits") (unlines (map show (M.toList hashes)))
  where
    escape '\n' = "\\n"
    escape '\r' = "\\r"
    escape '\t' = "\\t"
    escape '"' = "\\\""
    escape '\\' = "\\\\"
    escape c = [c]

module Git (discoverGit, convert) where

import Control.Monad (foldM, forM_, forM, unless, when, void)
import qualified Data.ByteString.Char8 as B
import Data.List (isPrefixOf, sort)
import qualified Data.Map.Strict as M
import Data.IORef
import Data.Maybe (catMaybes, listToMaybe)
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

type IndexEntry = (String,String,FilePath)

indexEntries :: B.ByteString -> IO [IndexEntry]
indexEntries bytes = forM (filter (not . B.null) (B.split '\0' bytes)) $ \entry -> do
  let (metadata,rest) = B.break (== '\t') entry
  file <- decode (B.drop 1 rest)
  case words (B.unpack metadata) of
    [mode,oid,_stage] -> pure (mode,oid,file)
    _ -> fail "Invalid Git index entry"

safeGitPath :: FilePath -> IO ()
safeGitPath f = when (isAbsolute f || any (`elem` [".","..",".git",".nog"]) (splitDirectories f))
  (fail ("Unsafe Git path " ++ f))

workingBytes :: FilePath -> FilePath -> IO (Maybe B.ByteString)
workingBytes dir f = do
  safeGitPath f
  path <- absolute (dir </> f)
  file <- catchIOError (Just <$> P.getSymbolicLinkStatus path) $ \e ->
    if isDoesNotExistError e then pure Nothing else ioError e
  case file of
    Nothing -> pure Nothing
    Just st -> do
      unless (P.isRegularFile st)
        (fail ("Unsupported working file " ++ path))
      Just <$> B.readFile path

-- Calling git status can execute a repository's clean filters. Compare the
-- index with HEAD and read ordinary working files directly instead.
inspect :: FilePath -> IO (Branch,[(Branch,String)],Bool,Edits)
inspect dir = do
  heads <- localRefs dir
  b <- if null heads then pure "unborn" else line dir ["rev-parse","--abbrev-ref","HEAD"]
  count <- line dir ["rev-list","--count","--branches"]
  entries <- if null heads then pure [] else treeEntries dir "HEAD"
  index <- indexEntries =<< git dir ["ls-files","--stage","-z"]
  let headMap = M.fromList [(f,(mode,oid)) | (mode,oid,f) <- entries]
      indexMap = M.fromList [(f,(mode,oid)) | (mode,oid,f) <- index]
      expected = [(mode,oid,f) | (mode,oid,f) <- entries]
      staged = expected /= index
      paths = M.keys (M.union headMap indexMap)
  edits <- fmap catMaybes $ forM paths $ \f -> do
    safeGitPath f
    let modes = [mode | (mode,_) <- catMaybes [M.lookup f headMap, M.lookup f indexMap]]
    forM_ modes $ \mode -> unless (mode `elem` ["100644","100755"])
      (fail ("Unsupported Git mode " ++ mode ++ " at " ++ (dir </> f)))
    original <- case M.lookup f headMap of
      Nothing -> pure Nothing
      Just (_,oid) -> Just <$> git dir ["cat-file","blob",oid]
    value <- workingBytes dir f
    pure (if value == original then Nothing else Just (f, B.unpack <$> value))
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

catFileBatch :: FilePath -> [String] -> IO (M.Map String String)
catFileBatch _ [] = pure M.empty
catFileBatch dir oids = do
  cmd <- command dir ["cat-file","--batch"]
  withCreateProcess cmd { std_in = CreatePipe } $ \input output _ ph -> do
    inputHandle <- maybe (fail "Missing Git batch input pipe") pure input
    outputHandle <- maybe (fail "Missing Git batch output pipe") pure output
    hSetBinaryMode inputHandle True
    hSetBinaryMode outputHandle True
    forM_ oids $ \oid -> B.hPutStr inputHandle (B.pack oid <> B.singleton '\n')
    hFlush inputHandle
    values <- forM oids $ \oid -> do
      header <- B.hGetLine outputHandle
      case words (B.unpack header) of
        [returned,"blob",size] | returned == oid, Just n <- readMaybe size -> do
          body <- B.hGet outputHandle n
          _ <- B.hGet outputHandle 1
          pure (oid,B.unpack body)
        _ -> fail ("Invalid Git cat-file batch response for " ++ oid ++ ": " ++ show header)
    hClose inputHandle
    code <- waitForProcess ph
    unless (code == ExitSuccess) (fail "Git cat-file batch failed")
    pure (M.fromList values)

readTree :: BlobCache -> FilePath -> String -> IO (M.Map FilePath String, M.Map FilePath String)
readTree cache dir h = do
  entries <- treeEntries dir h
  cached <- readIORef cache
  let missing = M.keys (M.fromList [(oid,()) | (_,oid,_) <- entries, M.notMember oid cached])
  fetched <- catFileBatch dir missing
  modifyIORef' cache (`M.union` fetched)
  blobs <- readIORef cache
  values <- forM entries $ \(mode,oid,file) -> do
    unless (mode `elem` ["100644","100755"]) (fail ("Unsupported Git mode " ++ mode ++ " at " ++ (dir </> file) ++ " in " ++ h))
    content <- maybe (fail ("Missing Git blob " ++ oid)) pure (M.lookup oid blobs)
    pure ((file,content),(file,mode))
  pure (M.fromList [(file,content) | ((file,content),_) <- values],
        M.fromList [(file,mode) | ((file,_),(file',mode)) <- values, file == file'])

readRevision :: BlobCache -> FilePath -> String -> IO Revision
readRevision cache dir h = do
  raw <- git dir ["show","-s","--no-notes","--no-show-signature","--format=format:%P%x00%an <%ae>%x00%at%x00%B",h]
  fields <- mapM decode (B.split '\0' raw)
  case fields of
    [ps,who,seconds,msg] | Just t <- readMaybe seconds -> do
      (contents,modes) <- readTree cache dir h
      pure (Revision h (words ps) who (posixSecondsToUTCTime (fromInteger t)) msg contents modes)
    _ -> fail ("Invalid commit " ++ h)

readSource :: FilePath -> ProjectId -> FilePath -> IO (Source,Edits)
readSource src rootId dir = do
  (b,heads,staged,edits) <- inspect dir
  when staged (putStrLn ("Including staged and unstaged working-tree edits from " ++ dir))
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
    exportGit src r finish

setGitMode :: FilePath -> String -> IO ()
setGitMode path mode = case mode of
  "100644" -> P.setFileMode path 0o644
  "100755" -> P.setFileMode path 0o755
  _ -> fail ("Unsupported Git mode " ++ mode ++ " at " ++ path)

importCopy :: Repo -> [(FilePath,Source)] -> FilePath -> IO ()
importCopy r inputs out = do
  _ <- exportWorkspace out r >>= either fail pure
  let meta = out </> ".nog/git"
      items = [(p,rev) | (_,Source p _ _ _ revs) <- inputs, rev <- revs]
      provenance = [(p,h) | (p,Revision h _ _ _ _ _ _) <- items]
      modes = [(workspace r,n,p,f,mode)
              | (n,(p,Revision _ _ _ _ _ _ revisionModes)) <- zip [1::Int ..] items
              , (f,mode) <- M.toList revisionModes]
  createDirectory meta
  writeFile (meta </> "commits") (unlines [show (n,p,h) | (n,(p,h)) <- zip [1::Int ..] provenance])
  writeFile (meta </> "modes") (unlines [show row | row <- modes])
  forM_ inputs $ \(dir,Source p rel b heads _) -> do
    let bundle = meta </> p <.> "bundle"
    void (git dir ["bundle","create",bundle,"HEAD","--branches","--tags"])
    saved <- git dir ["bundle","list-heads",bundle] >>= decode
    current <- localRefs dir
    let recordedRefs = lines saved
    unless (current == heads && lookup b heads == lookup "HEAD" [(key,val) | row <- recordedRefs, [val,key] <- [words row]] &&
            all (\(name,h) -> (h ++ " refs/heads/" ++ name) `elem` recordedRefs) heads)
      (fail "Git refs changed during conversion")
    currentTree <- treeEntries dir "HEAD"
    let mount = M.findWithDefault "" p (projectPaths (working r))
    forM_ currentTree $ \(mode,_,file) -> setGitMode (out </> mount </> file) mode
    writeFile (meta </> p <.> "source") (show (dir,rel,b,heads) ++ "\n")

type ModeTable = M.Map (String,Int,ProjectId,FilePath) String

readModeTable :: FilePath -> IO ModeTable
readModeTable dir = catchIOError (do
  rows <- lines <$> readFile (dir </> ".nog/git/modes")
  pairs <- forM rows $ \row -> case readMaybe row of
    Just (ns,n,p,f,mode) -> pure ((ns,n,p,f),mode)
    Nothing -> fail "Invalid Git mode metadata"
  pure (M.fromList pairs)) $ \e ->
  if isDoesNotExistError e then pure M.empty else ioError e

currentFileModes :: FilePath -> Repo -> IO (M.Map FilePath String)
currentFileModes dir r = fmap M.fromList $ forM (M.keys (filesystem (working r))) $ \file -> do
  st <- P.getSymbolicLinkStatus (dir </> file)
  let execute = P.fileMode st `P.intersectFileModes` 0o111 /= 0
  pure (file, if execute then "100755" else "100644")

logicalPath :: Snapshot -> FilePath -> Maybe (ProjectId,FilePath)
logicalPath snap file = listToMaybe
  [ (p,makeRelative mount file)
  | (p,mount) <- M.toList (projectPaths snap)
  , let rel = makeRelative mount file
  , not (isAbsolute rel)
  , rel /= ".."
  , not (".." `isPrefixOf` rel)
  ]

exportGit :: FilePath -> Repo -> ((FilePath -> IO ()) -> IO ()) -> IO ()
exportGit src r finish = do
  unless (working r == tree (base r) && not (detached r))
    (fail "Select a branch and commit pending changes before export")
  let b = active r (root r)
      refs = [(name',f) | ((p,name'),f) <- M.toList (branches r), p == root r]
  unless (M.member (root r,b) (branches r))
    (fail "Active root branch is missing")
  let order = ordered r
      marks = M.fromList (zip order [1::Int ..])
      mark k = ":" ++ show (marks M.! k)
      ref k = "refs/nog/commits/" ++ show (marks M.! k)
      matching f = [k | k <- M.elems (tips f), recorded (graph r M.! k) == f]
  heads <- forM refs $ \(branchName,f) -> do
    void (git "/" ["check-ref-format","refs/heads/" ++ branchName])
    let target = if branchName == b then base r else f
    pure (branchName,target,matching target)
  let mixed = [(name,f) | (name,f,[]) <- heads]
      mixedMarks = M.fromList (zip (map fst mixed) [length order + 1 ..])
      mixedMark name = ":" ++ show (mixedMarks M.! name)
      headMark (_,_,k:_) = mark k
      headMark (name,_,[]) = mixedMark name
      headFrame (_,_, k:_) = recorded (graph r M.! k)
      headFrame (_,f,[]) = f
  modes <- readModeTable src
  currentModes <- currentFileModes src r
  putStrLn ("Exporting " ++ show (length order + length mixed) ++ " commits and root branches " ++ unwords (map (\(name,_,_) -> name) heads))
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
          let mode = case logicalPath (tree (recorded c)) file of
                Just (p,f) -> M.findWithDefault (M.findWithDefault "100644" file currentModes)
                  (fst k,snd k,p,f) modes
                Nothing -> M.findWithDefault "100644" file currentModes
          send ("M " ++ mode ++ " inline \"" ++ concatMap escape file ++ "\"")
          block (B.pack contents)
        send ""
      forM_ mixed $ \(name',frame) -> do
        let parentIds = unique (M.elems (tips frame))
            parentHashes = map mark parentIds
        send ("commit refs/nog/branches/" ++ name')
        send ("mark " ++ mixedMark name')
        send "committer NoG <nog@localhost> 0 +0000"
        block (encode ("Mixed branch " ++ name'))
        case parentHashes of
          [] -> pure ()
          (first:rest) -> do
            send ("from " ++ first)
            forM_ rest (send . ("merge " ++))
        send "deleteall"
        forM_ (M.toList (filesystem (tree frame))) $ \(file,contents) -> do
          let mode = case logicalPath (tree frame) file of
                Just (p,f) -> case M.lookup p (tips frame) of
                  Just parentId -> M.findWithDefault (M.findWithDefault "100644" file currentModes)
                    (fst parentId,snd parentId,p,f) modes
                  Nothing -> M.findWithDefault "100644" file currentModes
                Nothing -> M.findWithDefault "100644" file currentModes
          send ("M " ++ mode ++ " inline \"" ++ concatMap escape file ++ "\"")
          block (B.pack contents)
        send ""
      forM_ heads $ \headSpec@(name',_,_) -> do
        send ("reset refs/heads/" ++ name')
        send ("from " ++ headMark headSpec)
        send ""
      send "done"
      hClose h
      code <- waitForProcess ph
      unless (code == ExitSuccess) (fail "Git import stream rejected")
    hashes <- M.fromList <$> mapM (\k -> (,) k <$> line out ["rev-parse",ref k]) order
    cache <- newIORef M.empty
    forM_ order $ \k -> do
      let oid = hashes M.! k
      (paths,_) <- readTree cache out oid
      ps <- words <$> line out ["show","-s","--format=%P",oid]
      unless (paths == filesystem (tree (recorded (graph r M.! k))) && ps == map (hashes M.!) (parents r k))
        (fail ("Export verification failed for " ++ show k))
    forM_ heads $ \headSpec@(name,_,_) -> do
      oid <- line out ["rev-parse","refs/heads/" ++ name]
      (paths,_) <- readTree cache out oid
      unless (paths == filesystem (tree (headFrame headSpec)))
        (fail ("Branch export verification failed for " ++ name))
    void (git out ["read-tree","--reset","-u","HEAD"])
    forM_ (M.toList (filesystem (working r))) $ \(path,bytes) -> do
      value <- B.readFile (out </> path)
      unless (value == B.pack bytes) (fail ("Git checkout changed bytes at " ++ path))
    void (git out ["fsck","--full","--no-dangling"])
    writeFile (out </> ".git/nog-commits") (unlines (map show (M.toList hashes)))
  where
    unique [] = []
    unique (x:xs) = x : unique (filter (/= x) xs)
    escape '\n' = "\\n"
    escape '\r' = "\\r"
    escape '\t' = "\\t"
    escape '"' = "\\\""
    escape '\\' = "\\\\"
    escape c = [c]

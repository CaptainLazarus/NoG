module Git.Read
  ( findRepos, localRefs, discoverGit, trackedPaths, treeEntries, BlobCache, readTree, readSource ) where

import Control.Monad (forM_, forM, unless, when)
import qualified Data.ByteString.Char8 as B
import Data.List (sort)
import qualified Data.Map.Strict as M
import Data.IORef
import Data.Maybe (catMaybes)
import Data.Time.Clock.POSIX (posixSecondsToUTCTime)
import NoG
import NoG.Git
import Paths (absolute, fresh, nestedNotice)
import System.Directory
import System.Exit (ExitCode(..))
import System.FilePath
import System.IO
import qualified System.Posix.Files as P
import System.IO.Error (catchIOError, isDoesNotExistError)
import System.Process
import Text.Read (readMaybe)
import Git.Process (command, git, decode, line)
import Timing (timed)

findRepos :: Bool -> FilePath -> IO [FilePath]
findRepos recursive src = do
  entries <- sort <$> listDirectory src
  let found = ".git" `elem` entries
  submodule <- if found then isSubmodule src else pure False
  when submodule (putStrLn ("Skipping Git submodule " ++ src))
  if submodule then pure [] else do
    findReposBody recursive src entries found

findReposBody :: Bool -> FilePath -> [FilePath] -> Bool -> IO [FilePath]
findReposBody recursive src entries found = do
  when found $ do
    link <- pathIsSymbolicLink (src </> ".git")
    when link (fail ("Symlinked metadata at " ++ src))
  nested <- if not recursive then pure [] else fmap concat $ forM entries $ \entry -> do
    let path = src </> entry
    link <- pathIsSymbolicLink path
    directory <- doesDirectoryExist path
    if entry `elem` [".git",".nog"] || link || not directory then pure [] else do
      boundary <- doesPathExist (path </> ".nog")
      if boundary then hPutStrLn stderr (nestedNotice path) >> pure [] else findRepos True path
  pure ([src | found] ++ nested)

isSubmodule :: FilePath -> IO Bool
isSubmodule dir = catchIOError (do
  marker <- git dir ["rev-parse","--show-superproject-working-tree"] >>= decode
  pure (not (null marker))) $ \e ->
  if isDoesNotExistError e then pure False else ioError e

localRefs :: FilePath -> IO [(String,String)]
localRefs dir = do
  output <- git dir ["for-each-ref","--format=%(refname:strip=2) %(objectname)","refs/heads"] >>= decode
  forM (lines output) $ \entry -> case words entry of
    [b,h] -> pure (b,h)
    _ -> fail "Invalid Git branch"

type Edits = [(FilePath,Maybe Content)]
type IndexEntry = (String,String,FilePath)

indexEntries :: B.ByteString -> IO [IndexEntry]
indexEntries bytes = filter ((/= "160000") . fst3) <$> forM (filter (not . B.null) (B.split '\0' bytes)) (\entry -> do
  let (metadata,rest) = B.break (== '\t') entry
  file <- decode (B.drop 1 rest)
  case words (B.unpack metadata) of
    [mode,oid,_stage] -> pure (mode,oid,file)
    _ -> fail "Invalid Git index entry")
  where
    fst3 (x,_,_) = x

trackedPaths :: FilePath -> IO [FilePath]
trackedPaths dir = do
  entries <- indexEntries =<< git dir ["ls-files","--stage","-z"]
  pure (map third entries)
  where
    third (_,_,path) = path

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
      unless (P.isRegularFile st) (fail ("Unsupported working file " ++ path))
      Just <$> B.readFile path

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
    pure (if value == original then Nothing else Just (f, value))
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

treeEntries :: FilePath -> String -> IO [(String,String,FilePath)]
treeEntries dir h = do
  listing <- git dir ["ls-tree","-rz",h]
  entries <- forM (filter (not . B.null) (B.split '\0' listing)) $ \entry -> do
    let (metadata,rest) = B.break (== '\t') entry
    file <- decode (B.drop 1 rest)
    case words (B.unpack metadata) of
      [mode,_,oid] -> pure (mode,oid,file)
      _ -> fail ("Invalid tree in " ++ h)
  pure (filter ((/= "160000") . fst3) entries)
  where
    fst3 (x,_,_) = x

type BlobCache = IORef (M.Map String B.ByteString)

showProgress :: String -> Int -> Int -> IO ()
showProgress label done total = do
  let width = 32
      filled = if total <= 0 then width else min width (done * width `div` total)
      bar = replicate filled '#' ++ replicate (width - filled) '-'
      percent = if total <= 0 then 100 else done * 100 `div` total
  putStr ("\r" ++ label ++ " [" ++ bar ++ "] " ++ show percent ++ "% (" ++ show done ++ "/" ++ show total ++ ")")
  hFlush stdout
  when (done >= total) (putStrLn "")

catFileBatch :: FilePath -> [String] -> IO (M.Map String B.ByteString)
catFileBatch _ [] = pure M.empty
catFileBatch dir oids = do
  cmd <- command dir ["cat-file","--batch"]
  withCreateProcess cmd { std_in = CreatePipe } $ \input output _ ph -> do
    inputHandle <- maybe (fail "Missing Git batch input pipe") pure input
    outputHandle <- maybe (fail "Missing Git batch output pipe") pure output
    hSetBinaryMode inputHandle True
    hSetBinaryMode outputHandle True
    let -- Keep requests bounded so Git cannot fill its output pipe before we
        -- start draining it, while avoiding a flush and pipe round trip for
        -- every individual blob.
        chunks _ [] = []
        chunks n xs = let (here,rest) = splitAt n xs in here : chunks n rest
        readChunk batch = do
          mapM_ (\oid -> B.hPutStr inputHandle (B.pack oid <> B.singleton '\n')) batch
          hFlush inputHandle
          forM batch $ \oid -> do
            header <- B.hGetLine outputHandle
            case words (B.unpack header) of
              [returned,"blob",size] | returned == oid, Just n <- readMaybe size -> do
                body <- B.hGet outputHandle n
                _ <- B.hGet outputHandle 1
                pure (oid,body)
              _ -> fail ("Invalid Git cat-file batch response for " ++ oid ++ ": " ++ show header)
    values <- concat <$> mapM readChunk (chunks 64 oids)
    hClose inputHandle
    code <- waitForProcess ph
    unless (code == ExitSuccess) (fail "Git cat-file batch failed")
    pure (M.fromList values)

readTree :: BlobCache -> FilePath -> String -> IO (M.Map FilePath Content, M.Map FilePath String)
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
  (b,heads,staged,edits) <- timed ("inspect " ++ dir) (inspect dir)
  when staged (putStrLn ("Including staged and unstaged working-tree edits from " ++ dir))
  unless (b `elem` map fst heads) (fail ("A checked-out local branch with commits is required in " ++ dir))
  shallow <- line dir ["rev-parse","--is-shallow-repository"]
  when (shallow == "true") (fail "Shallow history cannot be imported")
  hashes <- lines <$> (git dir ["rev-list","--reverse","--topo-order","--branches"] >>= decode)
  cache <- newIORef M.empty
  putStrLn ("Reading " ++ show (length hashes) ++ " commits from " ++ dir ++ " (newest first)...")
  -- Read the checked-out end of history first so the current files and recent
  -- objects become available before older history is expanded. Assembly still
  -- receives chronological revisions and therefore preserves parent order.
  revisions <- timed ("read commits " ++ dir)
    (reverse <$> forM (zip [1 :: Int ..] (reverse hashes)) (\(n,h) -> do
      showProgress ("  Reading history") n (length hashes)
      readRevision cache dir h))
  putStrLn ("Finished reading history from " ++ dir)
  p <- if dir == src then pure rootId else fresh
  pure (Source p (if dir == src then "" else makeRelative src dir) b heads revisions,edits)

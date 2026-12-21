module NoG.Workspace
  ( initWorkspace, openWorkspace, trackFile, updateWorkspace ) where

import Control.Exception (bracket, bracketOnError, onException)
import Control.Monad (forM_, unless, when)
import qualified Data.ByteString.Char8 as B
import qualified Data.ByteString.Lazy as L
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import GHC.IO.Handle.Lock (LockMode(ExclusiveLock), hTryLock)
import NoG
import NoG.Types (updateSource)
import Data.Unique (newUnique, hashUnique)
import NoG.Storage
import System.Directory
import System.FilePath
import System.IO
import System.IO.Error (catchIOError, isDoesNotExistError, tryIOError)
import System.Posix.Files
import System.Posix.IO (OpenMode(ReadOnly), closeFd, defaultFileFlags, handleToFd, openFd)
import System.Posix.Temp (mkdtemp)
import System.Posix.Unistd (fileSynchronise)

result :: IO a -> IO (Result a)
result action = either (Left . show) Right <$> tryIOError action

check :: Result a -> IO a
check = either fail pure

status :: FilePath -> IO (Maybe FileStatus)
status path = catchIOError (Just <$> getSymbolicLinkStatus path) $ \e ->
  if isDoesNotExistError e then pure Nothing else ioError e

directory :: FilePath -> IO Bool
directory path = do
  entry <- status path
  case entry of
    Nothing -> pure False
    Just st | isDirectory st -> pure True
            | otherwise -> fail ("Expected directory at " ++ path)

-- Inspect each component before descending. Never follow a workspace symlink.
walk :: FilePath -> Bool -> FilePath -> IO ()
walk dir create path = mapM_ visit (scanl1 (</>) (splitDirectories path))
  where
    visit rel = do
      let full = dir </> rel
      exists <- directory full
      when create $ do
        unless exists (createDirectory full)
        syncParent full
      forM_ [".nog",".git"] $ \marker -> do
        nested <- status (full </> marker)
        forM_ nested $ \_ -> fail ("Nested repository at " ++ full)

regular :: FilePath -> IO Bool
regular path = do
  entry <- status path
  case entry of
    Nothing -> pure False
    Just st | isRegularFile st && linkCount st == 1 -> pure True
            | otherwise -> fail ("Expected single regular file at " ++ path)

readLocal :: FilePath -> FilePath -> IO (Maybe String)
readLocal dir path = do
  let full = dir </> path
  when (takeDirectory path /= ".") (walk dir False (takeDirectory path))
  exists <- regular full
  if not exists then pure Nothing else do
    st <- getSymbolicLinkStatus full
    let execute = ownerExecuteMode `unionFileModes` groupExecuteMode `unionFileModes` otherExecuteMode
    when (fileMode st `intersectFileModes` execute /= nullFileMode)
      (fail ("Executable files are unsupported at " ++ path))
    Just . B.unpack <$> B.readFile full

syncPath :: FilePath -> IO ()
syncPath path = bracket (openFd path ReadOnly Nothing defaultFileFlags) closeFd fileSynchronise

syncParent :: FilePath -> IO ()
syncParent = syncPath . takeDirectory . dropTrailingPathSeparator

-- Publish only flushed bytes. After rename a failed directory sync means
-- publication is uncertain. Never undo it or try to remove the old temp name.
atomicWrite :: FilePath -> L.ByteString -> IO ()
atomicWrite path bytes = do
  bracketOnError (openBinaryTempFile (takeDirectory path) ".nog-write")
    (\(tmp,h) -> hClose h >> removeFile tmp) $ \(tmp,h) -> do
      L.hPut h bytes
      hFlush h
      bracket (handleToFd h) closeFd fileSynchronise
      renameFile tmp path
  syncParent path

-- Persist each new ancestor, including the workspace root itself.
ensureRoot :: FilePath -> IO ()
ensureRoot path = do
  exists <- doesDirectoryExist path
  unless exists $ do
    let parentDir = takeDirectory path
    when (parentDir == path) (fail ("Missing filesystem root " ++ path))
    ensureRoot parentDir
    createDirectory path
    syncParent path

load :: FilePath -> IO Repo
load path = do
  exists <- regular path
  unless exists (fail ("Missing " ++ path))
  B.readFile path >>= check . decodeRepo . L.fromStrict

initWorkspace :: FilePath -> String -> ProjectId -> String -> IO (Result Repo)
initWorkspace dir ns p label = result $ do
  r <- check (newRepo ns p label)
  check (validateRepo r)
  let meta = dir </> ".nog"
  ensureRoot (dropTrailingPathSeparator dir)
  existing <- status meta
  forM_ existing $ \_ -> fail "Workspace metadata already exists"
  bracketOnError (mkdtemp (dir </> ".nog-init-")) removeDirectoryRecursive $ \stage -> do
    atomicWrite (stage </> "state") (encodeRepo r)
    renameDirectory stage meta
  syncPath dir
  pure r

-- Include missing tracked files from the base so recreating a deleted sibling
-- after a scoped commit is visible on the next open.
refresh :: FilePath -> Repo -> IO Repo
refresh dir r = do
  let s = working r
      paths = projectPaths s
      old = tree (base r)
      prior = projectPaths old
      unchanged (p,f) = M.lookup p paths == M.lookup p prior &&
        (projects s == projects old || either (const False) (const True) (editFile p f (Just "") r))
      tracked = M.keysSet (files s) <> S.filter unchanged (M.keysSet (files old))
      readOne (p,f) _ = readLocal dir (paths M.! p </> f)
  mapM_ (walk dir False) paths
  contents <- M.traverseWithKey readOne (M.fromSet (const ()) tracked)
  let current = s { files = M.mapMaybe id contents }
  check (validate (root r) current)
  pure r { working = current }

withWorkspace :: FilePath -> (FilePath -> Repo -> IO Repo) -> IO (Result Repo)
withWorkspace dir action = result $ do
  let meta = dir </> ".nog"
      state = meta </> "state"
      lock = meta </> "lock"
      pending = meta </> "pending"
  exists <- directory meta
  unless exists (fail "No NoG workspace")
  _ <- regular lock
  withFile lock AppendMode $ \h -> do
    locked <- hTryLock h ExclusiveLock
    unless locked (fail "Workspace busy")
    -- Finish a previous process's publication before reusing the journal.
    syncPath dir
    syncPath meta
    r <- load state
    interrupted <- regular pending
    when interrupted (rollback dir pending r)
    refresh dir r >>= action state

openWorkspace :: FilePath -> IO (Result Repo)
openWorkspace dir = withWorkspace dir (\_ -> pure)

-- Only explicit adoption may take ownership of a pre-existing file.
trackFile :: FilePath -> ProjectId -> FilePath -> IO (Result Repo)
trackFile dir p f = withWorkspace dir $ \state r -> do
  candidate <- check (editFile p f (Just "") r)
  check (validateRepo candidate)
  let path = projectPaths (working r) M.! p </> f
  value <- readLocal dir path >>= maybe (fail ("Missing " ++ path)) pure
  updated <- check (editFile p f (Just value) r)
  syncTracked dir (working updated) (tree (base r))
  atomicWrite state (encodeRepo updated)
  pure updated

-- Editors may have left dirty pages or directory entries. Include missing
-- base paths so an externally deleted file stays deleted after a commit.
syncTracked :: FilePath -> Snapshot -> Snapshot -> IO ()
syncTracked dir current previousTree = do
  mapM_ (syncPath . (dir </>)) (M.keys (filesystem current))
  syncDirectories dir current previousTree

syncDirectories :: FilePath -> Snapshot -> Snapshot -> IO ()
syncDirectories dir current previousTree = do
  let allPaths = M.keysSet (filesystem current) <> M.keysSet (filesystem previousTree)
      ancestors f = takeWhile (`notElem` ["","."]) (iterate takeDirectory f)
      dirs = S.fromList (concatMap ancestors
        (M.elems (projectPaths current) ++ map takeDirectory (S.toList allPaths)))
  forM_ (S.toDescList dirs) $ \rel -> do
    walk dir False rel
    exists <- directory (dir </> rel)
    when exists (syncPath (dir </> rel))
  syncPath dir

compatible :: Repo -> Repo -> IO ()
compatible r next =
  unless (root next == root r && workspace next == workspace r &&
          graph r `M.isSubmapOf` graph next) (fail "Incompatible repository")

updateWorkspace :: FilePath -> (Repo -> Result Repo) -> IO (Result Repo)
updateWorkspace dir operation = withWorkspace dir $ \state r -> do
  -- A snapshot saved by an earlier caller can have the same graph even
  -- after a disk edit. Require a result derived from this refreshed input.
  source <- Just . hashUnique <$> newUnique
  candidate <- check (operation r { updateSource = source })
  unless (updateSource candidate == source) (fail "Stale workspace update")
  let next = candidate { updateSource = Nothing }
  check (validateRepo next)
  compatible r next
  let pending = dir </> ".nog" </> "pending"
      before = working r
      after = working next
  syncTracked dir before (tree (base r))
  if before == after then atomicWrite state (encodeRepo next)
  else do
    reconcile dir Preflight before after
    atomicWrite state (encodeRepo r)
    atomicWrite pending (encodeRepo next)
    reconcile dir Apply before after `onException` rollback dir pending r
    renameFile pending state
    syncParent state
  pure next

-- The rename of pending to state is the commit point. Until then the old
-- state contains every byte needed to reverse an interrupted checkout.
rollback :: FilePath -> FilePath -> Repo -> IO ()
rollback dir pending r = do
  target <- load pending
  compatible r target
  reconcile dir Recover (working target) (working r)
  -- A previous recovery may have stopped between rename and directory sync.
  syncDirectories dir (working r) (working target)
  removeFile pending
  syncParent pending

data Step = Preflight | Apply | Recover deriving Eq

reconcile :: FilePath -> Step -> Snapshot -> Snapshot -> IO ()
reconcile dir step from to = do
  let old = filesystem from
      new = filesystem to
      apply = step /= Preflight
  mapM_ (walk dir apply) (projectPaths to)
  forM_ (M.keysSet old <> M.keysSet new) $ \path -> do
    let before = M.lookup path old
        after = M.lookup path new
        full = dir </> path
    when (before /= after) $ do
      actual <- readLocal dir path
      unless (actual == before || (step == Recover && actual == after))
        (fail ("Unrelated file or concurrent edit at " ++ path))
      when (apply && actual /= after) $ case after of
        Nothing -> removeFile full >> syncParent full
        Just value -> do
          when (takeDirectory path /= ".") (walk dir True (takeDirectory path))
          atomicWrite full (L.fromStrict (B.pack value))

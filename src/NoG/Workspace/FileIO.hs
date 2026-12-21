module NoG.Workspace.FileIO
  ( status, regular, directory, walk, readLocal, syncTracked, syncDirectories ) where

import Control.Monad (forM_, when, unless)
import qualified Data.ByteString as B
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import NoG (Snapshot, filesystem, projectPaths)
import NoG.Workspace.Durability
import System.Directory (createDirectory)
import System.FilePath
import System.IO.Error (catchIOError, isDoesNotExistError)
import System.Posix.Files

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

readLocal :: FilePath -> FilePath -> IO (Maybe B.ByteString)
readLocal dir path = do
  let full = dir </> path
  when (takeDirectory path /= ".") (walk dir False (takeDirectory path))
  exists <- regular full
  if not exists then pure Nothing else do
    st <- getSymbolicLinkStatus full
    let execute = ownerExecuteMode `unionFileModes` groupExecuteMode `unionFileModes` otherExecuteMode
    when (fileMode st `intersectFileModes` execute /= nullFileMode)
      (fail ("Executable files are unsupported at " ++ path))
    Just <$> B.readFile full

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

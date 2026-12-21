module NoG.Workspace.Durability
  ( syncPath, syncParent, atomicWrite, ensureRoot ) where

import Control.Exception (bracket, bracketOnError)
import Control.Monad (unless, when)
import qualified Data.ByteString.Lazy as L
import System.Directory
import System.FilePath
import System.IO
import System.Posix.IO (OpenMode(ReadOnly), closeFd, defaultFileFlags, handleToFd, openFd)
import System.Posix.Unistd (fileSynchronise)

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

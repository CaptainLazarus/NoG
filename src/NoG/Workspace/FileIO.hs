{-# LANGUAGE DeriveGeneric #-}
module NoG.Workspace.FileIO
  ( FileFingerprint, Manifest(..), contentDigest, status, regular, directory, walk, readLocal
  , fileFingerprint, readManifest, writeManifest, syncTracked, syncDirectories ) where

import Control.Monad (forM_, when, unless)
import Data.Binary (Binary, get, put)
import Data.Binary.Get (runGetOrFail)
import Data.Binary.Put (runPut)
import Data.Bits (xor)
import qualified Data.ByteString as B
import qualified Data.ByteString.Lazy as L
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Data.Word (Word64)
import GHC.Generics (Generic)
import NoG (Snapshot, filesystem, projectPaths)
import NoG.Workspace.Durability
import System.Directory (createDirectory, doesFileExist)
import System.FilePath
import System.IO.Error (catchIOError, isDoesNotExistError)
import System.Posix.Files

status :: FilePath -> IO (Maybe FileStatus)
status path = catchIOError (Just <$> getSymbolicLinkStatus path) $ \e ->
  if isDoesNotExistError e then pure Nothing else ioError e

-- The manifest is deliberately only a cache. A missing or malformed manifest
-- falls back to the safe full read on the next refresh.
data FileFingerprint = FileFingerprint Integer Integer Integer Integer Integer
  deriving (Eq, Show, Generic)

instance Binary FileFingerprint

data Manifest = Manifest Int (M.Map FilePath (Maybe FileFingerprint, Maybe Word64))
  deriving (Eq, Generic)

instance Binary Manifest

contentDigest :: B.ByteString -> Word64
contentDigest = B.foldl' step 14695981039346656037
  where
    step hash byte = (hash `xor` fromIntegral byte) * 1099511628211

fileFingerprint :: FilePath -> FilePath -> IO (Maybe FileFingerprint)
fileFingerprint dir path = do
  entry <- status (dir </> path)
  pure $ case entry of
    Just st | isRegularFile st && linkCount st == 1 ->
      Just (FileFingerprint (fromIntegral (deviceID st))
             (fromIntegral (fileID st))
             (fromIntegral (fileSize st))
             (round (modificationTimeHiRes st * 1000000000))
             (round (statusChangeTimeHiRes st * 1000000000)))
    _ -> Nothing

readManifest :: FilePath -> IO (Maybe Manifest)
readManifest path = do
  exists <- doesFileExist path
  if not exists then pure Nothing else do
    bytes <- B.readFile path
    pure $ case runGetOrFail get (L.fromStrict bytes) of
      Right (rest,_,value) | L.null rest -> Just value
      _ -> Nothing

writeManifest :: FilePath -> Manifest -> IO ()
writeManifest path value = atomicWrite path (runPut (put value))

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

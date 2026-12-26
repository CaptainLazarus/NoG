module Git.Recovery
  ( SyncBase(..), loadBase, writerFile, conversionFiles, addRecovery ) where

import Control.Monad (forM, forM_, unless)
import qualified Data.Aeson as A
import qualified Data.ByteString.Char8 as B
import qualified Data.ByteString.Lazy as L
import Git.Manifest
import Git.Metadata
import Git.Process (line)
import NoG
import NoG.Recovery
import NoG.Workspace (inspectWorkspace)
import Paths (absolute)
import System.Directory
import System.FilePath
import qualified System.Posix.Files as P

-- Explicit bases can copy bundles directly from disk. Archive recovery
-- supplies the same inputs to sync without materializing a temporary base.
data SyncBase = SyncBase Repo ExportModes [String] (FilePath -> IO ())

writerFile, archivePath, archiveFormat :: String
writerFile = "sync-writers"
archivePath = ".git/nog-recovery"
archiveFormat = "nog-recovery-v1"

conversionFiles :: FilePath -> IO [(FilePath,FilePath)]
conversionFiles dir = do
  meta <- absolute (dir </> ".nog/git")
  exists <- doesDirectoryExist meta
  names <- if exists then listDirectory meta else pure []
  forM names $ \file -> do
    let path = meta </> file
    st <- P.getSymbolicLinkStatus path
    unless (P.isRegularFile st) (fail ("Unsupported conversion metadata: " ++ file))
    pure (file,path)

-- Hash as a Git blob without storing an object or applying filters.
archiveHash :: FilePath -> IO String
archiveHash dir = line dir ["hash-object","--no-filters","--",archivePath]

addRecovery :: FilePath -> Repo -> ExportModes -> [(FilePath,FilePath)] -> Manifest -> IO Manifest
addRecovery out r (ExportModes _ modes) paths manifest = do
  either fail pure (checkManifest r [] manifest)
  metadata <- mapM (traverse B.readFile) paths
  let archive = Archive r modes metadata (A.encode manifest)
      path = out </> archivePath
  L.writeFile path (encodeArchive archive)
  restored <- L.readFile path >>= either fail pure . decodeArchive
  unless (archive == restored) (fail "Recovery archive verification failed")
  digest <- archiveHash out
  pure manifest { mRecovery = Just (RecoveryInfo archiveFormat archivePath digest) }

loadBase :: Maybe FilePath -> FilePath -> Manifest -> IO SyncBase
loadBase baseDir src manifest = do
  result@(SyncBase r _ writers _) <- case baseDir of
    Just dir -> do
      repo <- inspectWorkspace dir >>= either fail pure
      paths <- conversionFiles dir
      prior <- maybe (pure []) (fmap lines . readFile) (lookup writerFile paths)
      modes <- readExportModes dir repo
      pure (SyncBase repo modes prior (writeMetadata paths copyFile))
    Nothing -> restoreBase src manifest
  unless (working r == tree (base r) && not (detached r))
    (fail "Select a branch and commit pending changes in the NoG base before sync")
  either fail pure (checkManifest r writers manifest)
  pure result

-- Sync rebuilds the mode and writer tables after reconciliation.
writeMetadata :: [(FilePath,a)] -> (a -> FilePath -> IO ()) -> FilePath -> IO ()
writeMetadata entries write target = forM_ entries $ \(file,value) ->
  unless (file `elem` ["modes",writerFile]) (write value (target </> file))

restoreBase :: FilePath -> Manifest -> IO SyncBase
restoreBase src manifest = do
  info <- maybe (fail "Supply --base or use a complete export made with --with-recovery.")
                pure (mRecovery manifest)
  unless (rFormat info == archiveFormat && rPath info == archivePath)
    (fail "Unsupported recovery archive descriptor")
  path <- absolute (src </> archivePath)
  exists <- doesFileExist path
  unless exists (fail "Missing recovery archive")
  digest <- archiveHash src
  unless (digest == rGitBlob info) (fail "Recovery archive checksum mismatch")
  Archive r current metadata saved <- L.readFile path >>= either fail pure . decodeArchive
  unless (A.decode saved == Just manifest { mRecovery = Nothing } && workspace r == mWorkspaceId manifest)
    (fail "Recovery archive does not match the export manifest")
  either fail pure (requireComplete r (mAnchorProject manifest) (map pId (mProjects manifest)))
  let contents file = maybe "" B.unpack (lookup file metadata)
  modes <- parseModeTable (contents "modes")
  putStrLn "Verified archived NoG workspace."
  pure (SyncBase r (ExportModes modes current) (lines (contents writerFile))
        (writeMetadata metadata (flip B.writeFile)))

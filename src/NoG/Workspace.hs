module NoG.Workspace
  ( initWorkspace, openWorkspace, inspectWorkspace, inspectWorkspaceMetadata, inspectWorkspaceStatus, trackFile, trackFiles, updateWorkspace, exportWorkspace, publishCopy, atomicWrite ) where

import Control.Exception (bracketOnError)
import Control.Monad (forM_, unless)
import qualified Data.ByteString.Char8 as B
import qualified Data.Map.Strict as M
import Data.Unique (newUnique, hashUnique)
import NoG
import NoG.Types (updateSource)
import NoG.Storage
import NoG.Workspace.Conversion (publishCopy)
import NoG.Workspace.Durability
import NoG.Workspace.FileIO
import NoG.Workspace.Transaction
import System.Directory (createDirectory, removeDirectoryRecursive, renameDirectory)
import System.FilePath
import System.Posix.Temp (mkdtemp)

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

openWorkspace :: FilePath -> IO (Result Repo)
openWorkspace dir = withWorkspace dir (\_ -> pure)

-- Only explicit adoption may take ownership of a pre-existing file.
trackFile :: FilePath -> ProjectId -> FilePath -> IO (Result Repo)
trackFile dir p f = trackFiles dir [(p,f)]

-- A failed path leaves the entire batch untracked.
trackFiles :: FilePath -> [(ProjectId, FilePath)] -> IO (Result Repo)
trackFiles dir entries = withWorkspace dir $ \state r -> do
  let s = working r
      paths = projectPaths s
      additions = M.fromList [(key, B.empty) | key <- entries]
      withFiles extra = r { working = s { files = M.union extra (files s) } }
      readEntry (p,f) _ = do
        let path = paths M.! p </> f
        value <- readLocal dir path >>= maybe (fail ("Missing " ++ path)) pure
        pure value
  -- Validate all names and owners before reading any user-supplied path.
  check (validateRepo (withFiles additions))
  updated <- withFiles <$> M.traverseWithKey readEntry additions
  syncTracked dir (working updated) (tree (base r))
  atomicWrite state (encodeRepo updated)
  pure updated

-- Publish an independent, clean extract only after the whole tree is durable.
exportWorkspace :: FilePath -> Repo -> IO (Result Repo)
exportWorkspace dir repo = result $ do
  check (validateRepo repo)
  unless (working repo == tree (base repo)) (fail "Commit pending edits first")
  existing <- status dir
  forM_ existing $ \_ -> fail "Export destination already exists"
  let parentDir = takeDirectory dir
  initial <- check (newRepo (workspace repo) (root repo) "export")
  bracketOnError (mkdtemp (parentDir </> ".nog-export-")) removeDirectoryRecursive $ \stage -> do
    createDirectory (stage </> ".nog")
    _ <- publish stage (stage </> ".nog/state") initial repo
    syncPath stage
    renameDirectory stage dir
  syncPath parentDir
  pure repo

updateWorkspace :: FilePath -> (Repo -> Result Repo) -> IO (Result Repo)
updateWorkspace dir operation = withWorkspace dir $ \state r -> do
  -- A snapshot saved by an earlier caller can have the same graph even
  -- after a disk edit. Require a result derived from this refreshed input.
  source <- Just . hashUnique <$> newUnique
  candidate <- check (operation r { updateSource = source })
  unless (updateSource candidate == source) (fail "Stale workspace update")
  let next = candidate { updateSource = Nothing }
  publish dir state r next

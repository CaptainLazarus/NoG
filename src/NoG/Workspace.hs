module NoG.Workspace
  ( initWorkspace, openWorkspace, trackFile, updateWorkspace ) where

import Control.Exception (bracketOnError)
import Control.Monad (forM_, unless)
import qualified Data.ByteString.Char8 as B
import qualified Data.Map.Strict as M
import Data.Unique (newUnique, hashUnique)
import NoG
import NoG.Types (updateSource)
import NoG.Storage
import NoG.Workspace.Durability
import NoG.Workspace.FileIO
import NoG.Workspace.Transaction
import System.Directory (removeDirectoryRecursive, renameDirectory)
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
trackFile dir p f = withWorkspace dir $ \state r -> do
  candidate <- check (editFile p f (Just "") r)
  check (validateRepo candidate)
  let path = projectPaths (working r) M.! p </> f
  value <- readLocal dir path >>= maybe (fail ("Missing " ++ path)) pure
  updated <- check (editFile p f (Just (B.unpack value)) r)
  syncTracked dir (working updated) (tree (base r))
  atomicWrite state (encodeRepo updated)
  pure updated

updateWorkspace :: FilePath -> (Repo -> Result Repo) -> IO (Result Repo)
updateWorkspace dir operation = withWorkspace dir $ \state r -> do
  -- A snapshot saved by an earlier caller can have the same graph even
  -- after a disk edit. Require a result derived from this refreshed input.
  source <- Just . hashUnique <$> newUnique
  candidate <- check (operation r { updateSource = source })
  unless (updateSource candidate == source) (fail "Stale workspace update")
  let next = candidate { updateSource = Nothing }
  publish dir state r next

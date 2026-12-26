module NoG.Workspace.Transaction
  ( withWorkspace, inspectWorkspace, inspectWorkspaceMetadata, inspectWorkspaceStatus, publish, check, result ) where

import Control.Exception (onException)
import Control.Monad (forM_, unless, when)
import qualified Data.ByteString.Char8 as B
import qualified Data.ByteString.Lazy as L
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import GHC.IO.Handle.Lock (LockMode(ExclusiveLock), hTryLock)
import NoG
import NoG.Storage
import NoG.Workspace.Durability
import NoG.Workspace.FileIO
import System.Directory (renameFile, removeFile)
import System.FilePath
import System.IO (withFile, IOMode(AppendMode))
import System.IO.Error (tryIOError)

result :: IO a -> IO (Result a)
result action = either (Left . show) Right <$> tryIOError action

check :: Result a -> IO a
check = either fail pure

load :: FilePath -> IO Repo
load path = do
  exists <- regular path
  unless exists (fail ("Missing " ++ path))
  B.readFile path >>= check . decodeRepo . L.fromStrict

data CachePolicy = BypassCache | RebuildCache | UseCache deriving Eq

-- Include missing tracked files from the base so recreating a deleted sibling
-- after a scoped commit is visible on the next open.
refreshObserved :: CachePolicy -> FilePath -> Repo -> IO (Repo, S.Set (ProjectId,FilePath))
refreshObserved policy dir r = do
  let s = working r
      paths = projectPaths s
      old = tree (base r)
      prior = projectPaths old
      sameTree = projects s == projects old
      unchanged (p,f) = M.lookup p paths == M.lookup p prior &&
        (sameTree || either (const False) (const True) (editFile p f (Just B.empty) r))
      tracked = M.keysSet (files s) <> S.filter unchanged (M.keysSet (files old))
  let manifestPath = dir </> ".nog" </> "manifest"
  existingManifest <- if policy == BypassCache then pure Nothing else readManifest manifestPath
  let cached = case (policy, existingManifest) of
        (UseCache, Just (Manifest serial' entries)) | serial' == serial r -> entries
        _ -> M.empty
  mapM_ (walk dir False) paths
  let readOne (p,f) _ = do
        let path = paths M.! p </> f
        fingerprint <- if policy == BypassCache then pure Nothing else fileFingerprint dir path
        let key = (p,f)
            stateValue = M.lookup key (files s)
        case M.lookup path cached of
          Just (priorFingerprint, priorDigest)
            | fingerprint == priorFingerprint -> do
                let value = case priorDigest of
                      Nothing -> Nothing
                      Just _ -> stateValue
                    dirty = case priorDigest of
                      Nothing -> False
                      Just digest -> maybe True ((/= digest) . contentDigest) stateValue
                pure (value, fingerprint, dirty, priorDigest)
          _ -> do
            value <- readLocal dir path
            pure (value, fingerprint, value /= stateValue, contentDigest <$> value)
  contents <- M.traverseWithKey readOne (M.fromSet (const ()) tracked)
  let current = s { files = M.mapMaybe (\(value,_,_,_) -> value) contents }
      dirty = S.fromList [ key | (key,(_,_,isDirty,_)) <- M.toList contents, isDirty ]
      entries = M.fromList
        [ (paths M.! p </> f, (fingerprint, digest))
        | ((p,f),(_,fingerprint,_,digest)) <- M.toList contents ]
      manifest = Manifest (serial r) entries
  check (validate (root r) current)
  when (policy /= BypassCache && Just manifest /= existingManifest) (writeManifest manifestPath manifest)
  pure (r { working = current }, dirty)

-- Conversion must never acquire a write lock, recover the source or touch its cache.
inspectWorkspace :: FilePath -> IO (Result Repo)
inspectWorkspace dir = result (fst <$> inspect BypassCache dir)

inspectWorkspaceStatus :: FilePath -> IO (Result (Repo, S.Set (ProjectId,FilePath)))
inspectWorkspaceStatus dir = result (inspect UseCache dir)

inspect :: CachePolicy -> FilePath -> IO (Repo, S.Set (ProjectId,FilePath))
inspect policy dir = loadMetadata dir >>= refreshObserved policy dir

-- Completion needs only saved branch names and mounts. Avoid reading
-- tracked files, recovering journals or updating the status cache on Tab.
inspectWorkspaceMetadata :: FilePath -> IO (Result Repo)
inspectWorkspaceMetadata = result . loadMetadata

loadMetadata :: FilePath -> IO Repo
loadMetadata dir = do
  let meta = dir </> ".nog"
  exists <- directory meta
  unless exists (fail "No NoG workspace")
  pending <- regular (meta </> "pending")
  when pending (fail "Open the source workspace to finish recovery before export")
  load (meta </> "state")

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
    (current,_) <- refreshObserved RebuildCache dir r
    action state current

compatible :: Repo -> Repo -> IO ()
compatible r next =
  unless (root next == root r && workspace next == workspace r &&
          mergeParents r `M.isSubmapOf` mergeParents next && graph r `M.isSubmapOf` graph next) (fail "Incompatible repository")

publish :: FilePath -> FilePath -> Repo -> Repo -> IO Repo
publish dir state r next = do
  check (validateRepo next)
  compatible r next
  let pending = dir </> ".nog" </> "pending"
      before = working r
      after = working next
  syncTracked dir before (tree (base r))
  if before == after then atomicWrite state (encodeRepo next)
  else do
    let plan = changes before after
    reconcile dir Preflight plan
    atomicWrite state (encodeRepo r)
    atomicWrite pending (encodeRepo next)
    reconcile dir Apply plan `onException` rollback dir pending r
    renameFile pending state
    syncParent state
  pure next

-- The rename of pending to state is the commit point. Until then the old
-- state contains every byte needed to reverse an interrupted checkout.
rollback :: FilePath -> FilePath -> Repo -> IO ()
rollback dir pending r = do
  target <- load pending
  compatible r target
  reconcile dir Recover (changes (working target) (working r))
  -- A previous recovery may have stopped between rename and directory sync.
  syncDirectories dir (working r) (working target)
  removeFile pending
  syncParent pending

data Step = Preflight | Apply | Recover deriving Eq

-- Compute the same delta once for preflight and application. Convert only
-- changed contents to bytes, after the codec has validated their range.
data Change = Change FilePath (Maybe B.ByteString) (Maybe B.ByteString)
data Plan = Plan [FilePath] [Change]

changes :: Snapshot -> Snapshot -> Plan
changes from to = Plan (M.elems (projectPaths to))
  [ Change path before after
  | path <- S.toList (M.keysSet old <> M.keysSet new)
  , let before = M.lookup path old
        after = M.lookup path new
  , before /= after ]
  where
    old = filesystem from
    new = filesystem to

reconcile :: FilePath -> Step -> Plan -> IO ()
reconcile dir step (Plan mounts delta) = do
  let apply = step /= Preflight
  mapM_ (walk dir apply) mounts
  forM_ delta $ \(Change path before after) -> do
    let full = dir </> path
    actual <- readLocal dir path
    unless (actual == before || (step == Recover && actual == after))
      (fail ("Unrelated file or concurrent edit at " ++ path))
    when (apply && actual /= after) $ case after of
      Nothing -> removeFile full >> syncParent full
      Just value -> do
        when (takeDirectory path /= ".") (walk dir True (takeDirectory path))
        atomicWrite full (L.fromStrict value)

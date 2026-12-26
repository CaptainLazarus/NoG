-- Reconcile independent Git projections against a clean NoG workspace.
-- The adapter supplies revisions in parent-first order and validated origins.
module NoG.GitSync (Update(..), syncGit, projectParents) where

import Control.Monad (foldM, forM_, unless)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import NoG.Branch (active, clean)
import NoG.CommitGraph (lineage)
import NoG.Git (Source(..), Revision(..))
import NoG.Snapshot (localFiles, projectLocation, subtree)
import NoG.Storage (validateRepo)
import NoG.Types

type Hash = String
type Index = M.Map (ProjectId,Hash) CommitId

data Update = Update Source (M.Map Hash CommitId) [(FilePath,Maybe Content)]

-- Other projects' tips in a shared commit are not Git parents of this projection.
projectParents :: Repo -> ProjectId -> CommitId -> [CommitId]
projectParents r p k =
  [h | Just h <- [M.lookup k (graph r) >>= M.lookup p . previous]] ++
  case M.lookup k (mergeParents r) of
    Just (q,ks) | p == q -> ks
    _ -> []

replaceFiles :: ProjectId -> M.Map FilePath Content -> Snapshot -> Snapshot
replaceFiles p contents s = s { files =
  M.union (M.mapKeysMonotonic (\f -> (p,f)) contents)
          (M.filterWithKey (\(q,_) _ -> p /= q) (files s)) }

setTip :: Repo -> ProjectId -> CommitId -> Frame -> Frame
setTip r p k f = Frame (replaceFiles p contents (tree f)) (M.insert p k (tips f))
  where contents = localFiles (tree (recorded (graph r M.! k))) p

-- Imported Git identities survive repeated synchronization even when the
-- destination is assigned a fresh writer ID. Identical Git objects in two
-- independent projects are distinct unless the export records a shared origin.
syncGit :: String -> [Update] -> Repo -> Result (Repo,Index)
syncGit ns updates source = do
  clean source
  require (not (detached source) && M.member (root source,active source (root source)) (branches source))
          "Select a NoG base branch before sync"
  require (not (null ns) && ns /= workspace source && all ((/= ns) . fst) (M.keys (graph source)))
          "Use a fresh workspace identifier"
  let selected = M.fromList [(p,b) | Update (Source p _ b _ _) _ _ <- updates]
  require (not (null updates) && M.size selected == length updates) "Missing or duplicate Git project"
  (imported,index) <- foldM importProject (source { workspace = ns, serial = 0 },M.empty) updates
  merged <- foldM (mergeProject index) imported updates
  -- Keep explicit pins (including same-name pins). Where a Git checkout
  -- changed branch, isolate that choice from other projects in the copy.
  let chosen p = M.findWithDefault (active source p) p selected
      pin p t = M.member p (selections source) || maybe True ((/= chosen p) . chosen) (parent t)
      pins = M.mapWithKey (\p _ -> chosen p) (M.filterWithKey pin (projects (working source)))
      result = merged { selections = pins }
  validateRepo result
  pure (result,index)
  where
    known = M.fromList [((p,origin c),k) | (k,c) <- M.toList (graph source), p <- S.toList (changed c)]
    importProject acc (Update (Source p _ b refs revisions) exported _) = do
      require (M.member p (projects (working source))) ("Unknown project " ++ p)
      require (b `elem` map fst refs) ("Missing Git branch " ++ b)
      foldM (importOne p exported) acc revisions
    importOne p exported (r,index) (Revision h prev who time msg contents _) = do
      require (M.notMember (p,h) index) ("Duplicate Git revision " ++ h)
      ps <- mapM (\hash -> lookupE (p,hash) index) prev
      let ident = M.findWithDefault ("git-" ++ p ++ "-" ++ h,1) h exported
          add k next = Right (next,M.insert (p,h) k index)
      case M.lookup (p,ident) known of
        Just k -> do
          let c = graph source M.! k
          require (localFiles (tree (recorded c)) p == contents && projectParents source p k == ps)
                  ("Conflicting origin for project " ++ projectLocation (working source) p ++ " at " ++ h)
          add k r
        Nothing -> do
          require (M.notMember h exported) ("Missing NoG origin for " ++ h)
          let k = (ns,serial r + 1)
              f = Frame (replaceFiles p contents (working source)) (M.insert p k (tips (base source)))
              c = Commit ident (M.fromList [(p,x) | x <- take 1 ps]) (S.singleton p) f who time msg
              extra = if length ps > 1 then M.insert k (p,tail ps) (mergeParents r) else mergeParents r
          add k r { serial = snd k, graph = M.insert k c (graph r), mergeParents = extra }

mergeProject :: Index -> Repo -> Update -> Result Repo
mergeProject index r (Update (Source p path b refs _) _ edits) = do
  let label branchName = (if null path then "." else path) ++ " (" ++ p ++ "), branch " ++ branchName
      follows k old = old `elem` lineage (mergeParents r) (graph r) p k
      select branchName incoming local
        | follows incoming local = Right incoming
        | follows local incoming = Right local
        | otherwise = Left ("Divergent history for project " ++ label branchName)
      merge heads (branchName,h) = do
        incoming <- lookupE (p,h) index
        let key = (p,branchName)
            local = M.lookup key heads >>= M.lookup p . tips
        saved <- maybe (Right incoming) (select branchName incoming) local
        k <- case M.lookup p (tips (base r)) of
          Just current | active r p == branchName -> select branchName saved current
          _ -> Right saved
        let own = setTip r p k (M.findWithDefault (base r) key heads)
            -- Propagate a child advance to saved ancestor frames that had
            -- the same child tip. Keep independent pinned versions intact.
            advance (q,n) f
              | n == branchName && S.member p (subtree (tree f) q)
              , M.lookup p (tips f) == local = setTip r p k f
              | otherwise = f
        pure (M.insert key own (M.mapWithKey advance heads))
  heads <- foldM merge (branches r) refs
  headHash <- lookupE b (M.fromList refs)
  gitTip <- lookupE (p,headHash) index
  target <- lookupE (p,b) heads >>= lookupE p . tips
  let old = localFiles (tree (recorded (graph r M.! gitTip))) p
      frame = setTip r p target (base r)
      current = localFiles (tree frame) p
  forM_ edits $ \(file,value) ->
    unless (M.lookup file current == M.lookup file old || M.lookup file current == value)
      (Left ("Conflicting pending edit for project " ++ label b ++ " at " ++ file))
  let pending = foldr (\(file,value) -> M.alter (const value) file) current edits
  pure r { base = frame, working = replaceFiles p pending (working r), branches = heads }

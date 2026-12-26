module NoG.Transfer
  ( extract, extractProject, detach, attach, extractWithPins, detachWithPins, attachWithPins ) where

import Control.Monad (foldM, forM_)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Data.Time (UTCTime)
import NoG.Branch (active, clean, inheritAll)
import NoG.CommitGraph (lineage)
import NoG.Repository (advance)
import NoG.Snapshot
import NoG.Types

-- Extract the current membership, projecting shared commits once per workspace.
extract :: String -> ProjectId -> Repo -> Result Repo
extract ns p r = extractWithPins (pinMode (config r)) ns p r

extractWithPins :: PinMode -> String -> ProjectId -> Repo -> Result Repo
extractWithPins mode ns p r = do
  child <- extractWith ns p (subtree (working r) p) r
  if mode == Inherit then inheritAll (active child p) child else pure child

-- Project only the selected project, leaving descendant projects for their
-- own repositories during separate Git export.
extractProject :: String -> ProjectId -> Repo -> Result Repo
extractProject ns p r = extractWith ns p (S.singleton p) r

extractWith :: String -> ProjectId -> S.Set ProjectId -> Repo -> Result Repo
extractWith ns p ids r = do
  clean r
  require (not (null ns) && ns /= workspace r && all ((/= ns) . fst) (M.keys (graph r)))
          "Use a fresh workspace identifier"
  t <- lookupE p (projects s)
  let relevant = M.filter (not . S.disjoint ids . changed) (graph r)
      mapping = M.fromList (zip (M.keys relevant) [(ns,i) | i <- [1..]])
      refs = M.mapMaybe (`M.lookup` mapping) . flip M.restrictKeys ids
      projectFrame f =
        let sub = select ids (tree f)
            ps = projects sub
            mount q a | q == p = a { parent = Nothing }
                      | maybe False (`M.member` ps) (parent a) = a
                      | otherwise = a { parent = Just p }
            rooted = M.mapWithKey mount (M.insertWith (flip const) p t ps)
        in Frame (sub { projects = rooted }) (refs (tips f))
      projectNode c = c { recorded = projectFrame (recorded c), previous = refs (previous c)
                        , changed = S.intersection ids (changed c) }
      nodes = M.mapKeys (mapping M.!) (M.map projectNode relevant)
      extra = M.fromList [(mapping M.! k,(q,map (mapping M.!) ks))
                         | (k,(q,ks)) <- M.toList (mergeParents r), S.member q ids]
      frame = projectFrame (base r)
      heads = M.map projectFrame (M.filterWithKey (\(q,_) _ -> S.member q ids) (branches r))
      b = active r p
  validate p (tree frame)
  mapM_ (validate p . tree . recorded) nodes
  pure (Repo p ns (M.size nodes) (tree frame) frame nodes (M.insert (p,b) frame heads)
               (M.insert p b (M.restrictKeys (selections r) ids)) False extra defaultConfig Nothing)
  where s = working r

-- Record a structural change even if the owner's own file contents are identical.
structure :: ProjectId -> String -> UTCTime -> String -> Frame -> Repo -> Result Repo
structure owner who time msg f r = do
  require (not (detached r)) "Select a branch first"
  let pins = M.restrictKeys (selections r) (M.keysSet (projects (tree f)))
      settings = config r
      saved = M.restrictKeys (priorPins settings) (M.keysSet pins)
  advance (S.singleton owner) f who time msg r
    { working = tree f, selections = pins, config = settings { priorPins = saved } }

detach :: String -> ProjectId -> String -> UTCTime -> Repo -> Result (Repo, Repo)
detach ns p who time r = detachWithPins (pinMode (config r)) ns p who time r

detachWithPins :: PinMode -> String -> ProjectId -> String -> UTCTime -> Repo -> Result (Repo, Repo)
detachWithPins mode ns p who time r = do
  child <- extractWithPins mode ns p r
  t <- lookupE p (projects (working r))
  owner <- maybe (Left "Cannot detach root") Right (parent t)
  let ids = subtree (working r) p
      rest = Frame (outside ids (working r)) (M.withoutKeys (tips (base r)) ids)
  remaining <- structure owner who time ("Detach " ++ p) rest r
  pure (remaining,child)

attach :: ProjectId -> Repo -> String -> UTCTime -> Repo -> Result Repo
attach owner child who time r = attachWithPins (pinMode (config r)) owner child who time r

attachWithPins :: PinMode -> ProjectId -> Repo -> String -> UTCTime -> Repo -> Result Repo
attachWithPins mode owner source who time r = do
  clean source
  clean r
  _ <- lookupE owner (projects (working r))
  child <- if mode == Inherit then inheritAll (active r owner) source else pure source
  require (workspace child /= workspace r) "Workspace collision"
  let p = root child
      ids = M.keysSet (projects (working child))
      existing = subtree (working r) p
      known = M.fromList [((q,origin c),k) | (k,c) <- M.toList (graph r), q <- S.toList (changed c)]
      resolve q k = case M.lookup k (graph child) of
        Just c -> M.findWithDefault k (q,origin c) known
        Nothing -> k
      refs = M.mapWithKey resolve
      follows q = map (resolve q) . lineage (mergeParents child) (graph child) q
      compatible q = case M.lookup q (tips (base r)) of
        Nothing -> True
        Just k -> maybe False (elem k . follows q) (M.lookup q (tips (base child)))
  let sameChange q c k =
        let ours = tree (recorded (graph r M.! k))
            theirs = tree (recorded c)
        in localFiles ours q == localFiles theirs q &&
           fmap name (M.lookup q (projects ours)) == fmap name (M.lookup q (projects theirs))
  let location = projectLocation (working r)
  forM_ (M.elems (graph child)) $ \c -> forM_ (changed c) $ \q ->
    forM_ (M.lookup (q,origin c) known) $ \k ->
      require (sameChange q c k) ("Conflicting origin for project " ++ location q)
  forM_ existing $ \q -> require (compatible q)
    ("Divergent project histories for " ++ location q ++ " on " ++ active r q)
  forM_ (S.intersection ids (M.keysSet (projects (working r)) S.\\ existing)) $ \q ->
    Left ("Duplicate identity for project " ++ location q)
  let rest = Frame (outside existing (working r)) (M.withoutKeys (tips (base r)) existing)
      mount f =
        let sub = tree f
            mounted = sub { projects = M.adjust (\a -> a { parent = Just owner }) p (projects sub) }
        in Frame (combine (tree rest) mounted) (M.union (tips rest) (refs (tips f)))
      imported = M.map (\c -> c { previous = refs (previous c), recorded = mount (recorded c) })
                 (M.filter (\c -> any (\q -> M.notMember (q,origin c) known) (changed c)) (graph child))
      frame = mount (base child)
      incoming = M.map mount (branches child)
  require (M.null (M.intersection imported (graph r))) "Commit identity collision"
  mapM_ (validate (root r) . tree . recorded) imported
  let nodes = M.union imported (graph r)
      extra = M.union (mergeParents r) (M.map (\(q,ks) -> (q,map (resolve q) ks))
                 (M.restrictKeys (mergeParents child) (M.keysSet imported)))
  heads <- foldM (mergeHead extra nodes) (branches r) (M.toList incoming)
  let childPins = case mode of
        Preserve -> M.insert p (active child p) (selections child)
        Inherit -> M.empty
        Auto | active child p == active r owner -> M.delete p (selections child)
             | otherwise -> selections child
      retained = if mode == Auto then selections r else M.withoutKeys (selections r) existing
      joined = r { graph = nodes, mergeParents = extra, branches = heads
                 , selections = M.union childPins retained }
  structure owner who time ("Attach " ++ p) frame joined

-- A branch can advance through any descendant without moving the owner's
-- own tip. Compare all of its project histories, ignoring unrelated siblings.
mergeHead :: MergeParents -> CommitGraph -> BranchHeads
          -> ((ProjectId,Branch),Frame) -> Result BranchHeads
mergeHead extra nodes heads (key@(p,b),incoming) = case M.lookup key heads of
  Nothing -> accept
  Just local
    | extends local incoming -> accept
    | extends incoming local -> Right heads
    | otherwise -> Left ("Divergent branch " ++ b ++ " for project " ++ projectLocation (tree incoming) p)
  where
    accept = Right (M.insert key incoming heads)
    extends older newer = all follows (M.toList (M.restrictKeys (tips older) (subtree (tree older) p)))
      where
        follows (q,k) = maybe False (elem k . lineage extra nodes q) (M.lookup q (tips newer))

module NoG.Branch
  ( active, branch, switch, override, inherit, inheritAll, branchFrames, ancestors, scopeOf, clean, validateSelections ) where

import Control.Monad (foldM, forM_)
import Data.List (sortOn)
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as M
import Data.Set (Set)
import qualified Data.Set as S
import NoG.Snapshot
import NoG.Types

active :: Repo -> ProjectId -> Branch
active r p = case M.lookup p (selections r) of
  Just b -> b
  Nothing -> maybe "main" (active r) (M.lookup p (projects (working r)) >>= parent)

scopeOf :: Repo -> Scope -> ProjectId -> Set ProjectId
scopeOf r mode p = subtree s p S.\\ blocked
  where
    s = working r
    blocked = S.unions [subtree s q | mode == Inherited, q <- M.keys (selections r),
                        q /= p, S.member q (subtree s p)]

ancestors :: Repo -> ProjectId -> [ProjectId]
ancestors r p = p : if M.member p (selections r) then []
  else maybe [] (ancestors r) (M.lookup p (projects (working r)) >>= parent)

clean :: Repo -> Result ()
clean r = require (working r == tree (base r)) "Commit pending edits first"

-- A parent's branch keeps its own version of an overridden child.
-- The workspace and the commit snapshot can still show the mixed selection.
branchFrames :: Repo -> Frame -> Set ProjectId -> Result (Map (ProjectId,Branch) Frame)
branchFrames r frame ids = M.fromList <$> mapM save (S.toList ids)
  where
    save q = do
      let b = active r q
          key = (q,b)
          preserve f child = case M.lookup (child,b) (branches r) of
            Just source | M.member child (projects (tree f)) -> splice child source f
            _ -> pure f
      saved <- foldM preserve frame (boundaries r q)
      validate (root r) (tree saved)
      pure (key,saved)

branch :: ProjectId -> Branch -> Repo -> Result Repo
branch p b r = do
  require (M.notMember (p,b) (branches r))
    ("Branch " ++ b ++ " already exists for project " ++ projectLocation (working r) p)
  switch p b r

switch :: ProjectId -> Branch -> Repo -> Result Repo
switch p b r
  | p == root r = switchRoot b r
  | otherwise = allowManualSelection p r >> selectBranch False p b r

allowManualSelection :: ProjectId -> Repo -> Result ()
allowManualSelection p r =
  require (M.notMember p (priorPins (config r)))
    ("Project " ++ projectLocation (working r) p ++ " is pinned to " ++ active r p ++
     " by the active branch policy for " ++ active r (root r))

-- Resolve parent selections before descendants that inherit from them.
ordered :: Repo -> Map ProjectId a -> [(ProjectId,a)]
ordered r = sortOn (\(q,_) -> M.lookup q paths) . M.toList
  where paths = projectPaths (working r)

-- Restore the user's pins before applying another policy, so transitions
-- between two configured branches never save a temporary pin as the original.
switchRoot :: Branch -> Repo -> Result Repo
switchRoot b r = do
  clean r
  let settings = config r
      rules = M.findWithDefault M.empty b (policies settings)
      location = projectLocation (working r)
      restore repo (q,Just prior) = selectBranch True q prior repo
      restore repo (q,Nothing) = inheritAtMount q repo
      apply repo (q,target) = do
        require (M.member q (projects (working repo)))
          ("Policy project " ++ location q ++ " is missing on " ++ b)
        selectBranch True q target repo
  -- Ordinary switches create missing heads. Check against the original
  -- graph first so a switch cannot accidentally manufacture a policy target.
  forM_ (ordered r rules) $ \(q,target) ->
    require (M.member (q,target) (branches r))
      ("Missing policy target " ++ target ++ " for project " ++ location q ++ " on " ++ b)
  restored <- foldM restore r (ordered r (priorPins settings))
  selected <- selectBranch False (root r) b restored
  let saved = M.mapWithKey (\q _ -> M.lookup q (selections selected)) rules
  result <- foldM apply selected (ordered selected rules)
  pure result { config = settings { priorPins = saved } }

-- A policy follows the project's identity. Selecting an older branch must
-- not undo the mapped project's current name or parent.
selectBranch :: Bool -> ProjectId -> Branch -> Repo -> Result Repo
selectBranch keepMount p b r = do
  clean r
  require (not (null b)) "Empty branch"
  require (not (detached r) || p == root r) "Select a root branch first"
  mount <- lookupE p (projects (working r))
  let old = base r
      source = M.findWithDefault old (p,b) (branches r)
      target = if keepMount then source { tree = (tree source)
                 { projects = M.insert p mount (projects (tree source)) } } else source
      pins = boundaries r p
  initial <- splice p target old
  restored <- foldM (\f q -> splice q old f) initial pins
  let next = r { base = restored, working = tree restored, detached = False
               , selections = M.insert p b (selections r) }
      created = M.fromSet (const target) (S.map (\q -> (q,b)) (scopeOf next Inherited p))
  validate (root r) (working next)
  pure next { branches = M.union (branches r) created }

boundaries :: Repo -> ProjectId -> [ProjectId]
boundaries r p = [q | q <- M.keys (selections r), q /= p,
  Just owner <- [M.lookup q (projects (working r)) >>= parent],
  S.member owner (scopeOf r Inherited p)]

override :: ProjectId -> Branch -> Repo -> Result Repo
override = switch

inherit :: ProjectId -> Repo -> Result Repo
inherit p r = do
  allowManualSelection p r
  inheritWith False p r

inheritAtMount :: ProjectId -> Repo -> Result Repo
inheritAtMount = inheritWith True

inheritWith :: Bool -> ProjectId -> Repo -> Result Repo
inheritWith keepMount p r = do
  t <- lookupE p (projects (working r))
  owner <- maybe (Left "Root has no parent") Right (parent t)
  let b = active r owner
  restored <- selectBranch keepMount p b r
  pure restored { selections = M.delete p (selections restored) }

-- A transferred tree always has a selected root. Change the selection
-- before dropping pins so descendants get the correct branch contents.
inheritAll :: Branch -> Repo -> Result Repo
inheritAll b r = do
  let p = root r
  selected <- if not (detached r) && active r p == b then pure r else selectBranch True p b r
  let pins = M.delete p (selections selected)
  inherited <- foldM (\repo (q,_) -> inheritAtMount q repo) selected (ordered selected pins)
  -- Extraction saves the mixed frame as the new root's head. Once all
  -- pins are removed, switching back must restore the inherited frame.
  let affected = S.fromList (concatMap (ancestors inherited) (M.keys pins))
  heads <- branchFrames inherited (base inherited) affected
  pure inherited { branches = M.union heads (branches inherited) }

validateSelections :: Repo -> Result ()
validateSelections r = do
  let pins = selections r
  require (if detached r then M.null pins else M.member (root r) pins) "Invalid root selection"
  forM_ (M.toList pins) $ \(p,b) -> do
    require (M.member p (projects (working r)) && not (null b)) "Invalid branch selection"
    require (M.member (p,b) (branches r) || (M.null (graph r) && p == root r && b == "main"))
          "Unknown selected branch"

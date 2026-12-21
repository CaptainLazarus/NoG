module NoG.Branch
  ( active, branch, switch, override, inherit, branchFrames, ancestors, scopeOf, clean, validateSelections ) where

import Control.Monad (foldM, forM_)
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
  require (M.notMember (p,b) (branches r)) "Branch exists"
  switch p b r

switch :: ProjectId -> Branch -> Repo -> Result Repo
switch p b r = do
  clean r
  require (not (null b)) "Empty branch"
  require (not (detached r) || p == root r) "Select a root branch first"
  _ <- lookupE p (projects (working r))
  let old = base r
      target = M.findWithDefault old (p,b) (branches r)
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
  t <- lookupE p (projects (working r))
  owner <- maybe (Left "Root has no parent") Right (parent t)
  let b = active r owner
  restored <- switch p b r
  pure restored { selections = M.delete p (selections restored) }

validateSelections :: Repo -> Result ()
validateSelections r = do
  let pins = selections r
  require (if detached r then M.null pins else M.member (root r) pins) "Invalid root selection"
  forM_ (M.toList pins) $ \(p,b) -> do
    require (M.member p (projects (working r)) && not (null b)) "Invalid branch selection"
    require (M.member (p,b) (branches r) || (M.null (graph r) && p == root r && b == "main"))
          "Unknown selected branch"

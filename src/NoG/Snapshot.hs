module NoG.Snapshot
  ( empty, subtree, projectPaths, projectLocation, localFiles, filesystem, validate, select, combine, outside, splice ) where

import Data.Map.Strict (Map)
import qualified Data.Map.Strict as M
import Data.Set (Set)
import qualified Data.Set as S
import qualified NoG.FileSystem as FS
import qualified NoG.ProjectTree as PT
import NoG.Types

empty :: Snapshot
empty = Snapshot M.empty M.empty

subtree :: Snapshot -> ProjectId -> Set ProjectId
subtree = PT.members . projects

projectPaths :: Snapshot -> Map ProjectId FilePath
projectPaths = PT.paths . projects

-- A definition may refer to a project absent from the selected branch.
projectLocation :: Snapshot -> ProjectId -> FilePath
projectLocation s = \p -> case M.lookup p paths of
  Just "" -> "."
  Just path -> path
  Nothing -> '@':p
  where paths = projectPaths s

localFiles :: Snapshot -> ProjectId -> Map FilePath Content
localFiles = FS.local . files

filesystem :: Snapshot -> Map FilePath Content
filesystem s = FS.materialize (projectPaths s) (files s)

validate :: ProjectId -> Snapshot -> Result ()
validate top s = do
  let ps = projects s
  PT.validateTree top ps
  require (all (\(p,_) -> M.member p ps) (M.keys (files s))) "Unknown file owner"
  FS.validateFiles (PT.mounts ps) (files s)

select :: Set ProjectId -> Snapshot -> Snapshot
select ids s = Snapshot (M.restrictKeys (projects s) ids)
                        (M.filterWithKey (\(p,_) _ -> S.member p ids) (files s))

combine :: Snapshot -> Snapshot -> Snapshot
combine a b = Snapshot (M.union (projects a) (projects b)) (M.union (files a) (files b))

outside :: Set ProjectId -> Snapshot -> Snapshot
outside ids s = select (M.keysSet (projects s) S.\\ ids) s

-- Replace one mounted tree and its history pointers together.
splice :: ProjectId -> Frame -> Frame -> Result Frame
splice p src dst = do
  _ <- lookupE p (projects (tree src))
  let remove = subtree (tree dst) p
      add = subtree (tree src) p
      rest = outside remove (tree dst)
  require (S.null (add `S.intersection` M.keysSet (projects rest))) "Project already mounted elsewhere"
  pure (Frame (combine rest (select add (tree src)))
       (M.union (M.withoutKeys (tips dst) remove) (M.restrictKeys (tips src) add)))

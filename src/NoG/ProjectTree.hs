module NoG.ProjectTree
  ( members, paths, validateTree, mounts ) where

import Data.Map.Strict (Map)
import qualified Data.Map.Strict as M
import qualified Data.Map.Lazy as Lazy
import Data.Set (Set)
import qualified Data.Set as S
import NoG.FileSystem (validPath)
import NoG.Types (Project(..), ProjectId, ProjectTree, Result, lookupE, require)
import System.FilePath ((</>))

mounts :: ProjectTree -> [(ProjectId, FilePath)]
mounts ps = [(q,f) | Project (Just q) f <- M.elems ps]

members :: ProjectTree -> ProjectId -> Set ProjectId
members ps top
  | M.notMember top ps = S.empty
  | otherwise = visit S.empty [top]
  where
    children = M.fromListWith (++) [(q,[p]) | (p,Project (Just q) _) <- M.toList ps]
    visit seen [] = seen
    visit seen (p:rest)
      | S.member p seen = visit seen rest
      | otherwise = visit (S.insert p seen) (M.findWithDefault [] p children ++ rest)

validateTree :: ProjectId -> ProjectTree -> Result ()
validateTree top ps = do
  t <- lookupE top ps
  require (parent t == Nothing && members ps top == M.keysSet ps) "Invalid hierarchy"
  require (all (not . null) (M.keys ps) && all (validPath . name) ps) "Invalid project"

-- Validated trees have one root and no cycles. Share each parent's path.
paths :: ProjectTree -> Map ProjectId FilePath
paths ps = result
  where
    result = Lazy.map path ps
    path (Project Nothing _) = ""
    path (Project (Just q) label) = result M.! q </> label

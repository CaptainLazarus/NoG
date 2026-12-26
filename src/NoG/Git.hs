-- The pure boundary between Git objects and NoG. Git histories are independent
-- until the integration frame. A historical frame has only its ancestor mounts.
module NoG.Git
  ( Revision(..), Source(..), assemble, ordered, parents, separateScope, manifestPath ) where

import Control.Monad (foldM)
import Data.Graph (graphFromEdges, topSort)
import Data.List (isPrefixOf, maximumBy, partition, sort)
import qualified Data.Map.Strict as M
import Data.Ord (comparing)
import qualified Data.Set as S
import Data.Time (UTCTime)
import NoG.CommitGraph (parentsOf)
import NoG.Repository (newRepo, initProject, advance)
import NoG.Snapshot (localFiles, projectPaths)
import NoG.Storage (validateRepo)
import NoG.Types
import System.FilePath (splitDirectories, joinPath, (</>))

data Revision = Revision String [String] String UTCTime String (M.Map FilePath Content) (M.Map FilePath String)
data Source = Source ProjectId FilePath Branch [(Branch,String)] [Revision]

manifestPath :: FilePath
manifestPath = "nog-export.json"

-- Count project edges, even when a mount spans several directories. Sorted
-- output paths ensure a parent repository is created before its children.
separateScope :: ProjectId -> Maybe Int -> Bool -> Repo
              -> Result ([(ProjectId,FilePath)], [FilePath])
separateScope anchor limit includeRoot r = do
  let snapshot = working r
      ps = projects snapshot
      children = M.fromListWith (++) [(q,[(p,name t)]) | (p,t) <- M.toList ps, Just q <- [parent t]]
      descendants q path depth = concat
        [ (mount,p,depth) : descendants p mount (depth+1)
        | (p,label) <- M.findWithDefault [] q children, let mount = path </> label ]
      within (_,_,n) = maybe True (n <=) limit
      (included,omitted) = partition within (sort (descendants anchor "" 1))
      selected = [(anchor,"") | includeRoot] ++ [(p,path) | (path,p,_) <- included]
      rootFiles = if includeRoot then M.keys (localFiles snapshot anchor) else []
      collides path = [manifestPath] `isPrefixOf` splitDirectories path
  require (M.member anchor ps) "Unknown export anchor"
  require (maybe True (>= 0) limit) "Invalid export depth"
  require (not (null selected)) "No projects selected for separate export"
  require (not (any collides (rootFiles ++ map snd selected)))
          ("Export metadata collision at " ++ manifestPath)
  pure (selected, [path | (path,_,_) <- omitted])

parents :: Repo -> CommitId -> [CommitId]
parents r k = unique (parentsOf (mergeParents r) k (graph r M.! k))
  where
    unique [] = []
    unique (x:xs) = x : unique (filter (/= x) xs)

ordered :: Repo -> [CommitId]
ordered r = [k | v <- reverse (topSort dag), let (k,_,_) = decode v]
  where
    (dag,decode,_) = graphFromEdges [(k,k,parents r k) | k <- M.keys (graph r)]

assemble :: String -> ProjectId -> String -> UTCTime -> [Source] -> Result Repo
assemble ns top label now sources = do
  require (not (null sources)) "No repositories to import"
  seed <- newRepo ns top label
  layout <- foldM mount seed sources
  let ps = projects (working layout)
      ancestor p = p : maybe [] ancestor (parent (ps M.! p))
      activeNames = M.fromList [(p,b) | Source p _ b _ _ <- sources]
      selected p = M.findWithDefault "main" p activeNames
      pins = M.insert top (selected top) (M.filterWithKey
        (\p b -> maybe False ((/= b) . selected) (parent (ps M.! p))) activeNames)
      items = [(p,rev) | Source p _ _ _ revs <- sources, rev <- revs]
      ids = M.fromList [((p,h),(ns,i)) | (i,(p,Revision h _ _ _ _ _ _)) <- zip [1..] items]
      resolve p h = lookupE (p,h) ids
      build (p,Revision h prev who time msg contents _modes) = do
        k <- resolve p h
        ks <- mapM (resolve p) prev
        let s = Snapshot (M.restrictKeys ps (S.fromList (ancestor p))) (M.mapKeys (\path -> (p,path)) contents)
            f = Frame s (M.singleton p k)
            refs = M.fromList [(p,x) | x <- take 1 ks]
            c = Commit k refs (S.singleton p) f who time msg
        pure ((k,c), [(k,(p,drop 1 ks)) | length ks > 1])
  entries <- mapM build items
  let nodes = M.fromList (map fst entries)
      extra = M.fromList (concatMap snd entries)
  heads <- M.fromList <$> sequence
    [do k <- resolve p h; pure ((p,b),recorded (nodes M.! k))
    | Source p _ _ refs _ <- sources, (b,h) <- refs]
  current <- mapM (\(p,b) -> lookupE (p,b) heads) (M.toList activeNames)
  let s = Snapshot ps (M.unions (map (files . tree) current))
      f = Frame s (M.unions (map tips current))
      start = layout { working = s, base = f, serial = length items, graph = nodes,
                       mergeParents = extra, selections = pins }
      -- Each saved branch restores its own files alongside the current children.
      compose (p,_) src = Frame
        (s { files = M.union (files (tree src)) (M.filterWithKey (\(q,_) _ -> p /= q) (files s)) })
        (M.union (tips src) (tips f))
      repo = start { branches = M.mapWithKey compose heads }
  result <- if M.size ps == 1 then pure repo else
    advance (S.singleton top) f "NoG" now "Integrate Git repositories" repo
  validateRepo result
  pure result
  where
    mount r (Source p path _ _ _)
      | p == top = Right r
      | otherwise = initProject q p (joinPath (drop (length prefix) parts)) r
      where
        parts = splitDirectories path
        (q,prefix) = maximumBy (comparing (length . snd))
          [(i,x) | (i,m) <- M.toList (projectPaths (working r)),
                   let x = splitDirectories m, x `isPrefixOf` parts]

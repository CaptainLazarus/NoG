module NoG.CommitGraph
  ( parentsOf, lineage, orderedHistory, record, validateGraph, validateRefs ) where

import Control.Monad (forM_)
import Data.Graph (graphFromEdges, topSort, stronglyConnComp, SCC(..))
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as M
import Data.Set (Set)
import qualified Data.Set as S
import Data.Time (UTCTime)
import NoG.Types

parentsOf :: MergeParents -> CommitId -> Commit -> [CommitId]
parentsOf extra k c = M.elems (previous c) ++ maybe [] snd (M.lookup k extra)

lineage :: MergeParents -> CommitGraph -> ProjectId -> CommitId -> [CommitId]
lineage extra nodes q start = visit S.empty [start]
  where
    visit _ [] = []
    visit seen (k:ks)
      | S.member k seen = visit seen ks
      | otherwise = k : visit (S.insert k seen) (first ++ others ++ ks)
      where
        first = maybe [] pure (M.lookup k nodes >>= M.lookup q . previous)
        others = case M.lookup k extra of
          Just (p,ids) | p == q -> ids
          _ -> []

orderedHistory :: MergeParents -> CommitGraph -> Map ProjectId CommitId -> [CommitId]
orderedHistory extra nodes refs =
  [k | v <- reverse (topSort dag), let (k,_,_) = decode v, S.member k reachable]
  where
    reachable = S.fromList (concat [lineage extra nodes q k | (q,k) <- M.toList refs])
    edges = [(k,k,parentsOf extra k c) | (k,c) <- M.toList nodes]
    (dag, decode, _) = graphFromEdges edges

record :: CommitId -> Set ProjectId -> Frame -> String -> UTCTime -> String -> Commit
record cid updates f who time msg = Commit cid (tips f) updates next who time msg
  where next = f { tips = M.union (M.fromSet (const cid) updates) (tips f) }

validateRefs :: CommitGraph -> Map ProjectId CommitId -> Result ()
validateRefs nodes refs = forM_ (M.toList refs) $ \(p,k) ->
  require (maybe False (S.member p . changed) (M.lookup k nodes)) "Invalid history pointer"

validateGraph :: MergeParents -> CommitGraph -> Result ()
validateGraph extra nodes = do
  forM_ (M.toList extra) $ \(k,(p,ks)) -> do
    c <- lookupE k nodes
    require (S.member p (changed c) && M.member p (previous c) && not (null ks)) "Invalid merge"
    mapM_ (validateRefs nodes . M.singleton p) ks
  mapM_ (validateRefs nodes . previous) nodes
  require (all acyclic (stronglyConnComp edges)) "Cycle in commit graph"
  where
    edges = [((),k,parentsOf extra k c) | (k,c) <- M.toList nodes]
    acyclic (AcyclicSCC _) = True
    acyclic _ = False

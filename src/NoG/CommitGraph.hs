module NoG.CommitGraph
  ( lineage, orderedHistory, record, validateGraph, validateRefs ) where

import Control.Monad (forM_)
import Data.Graph (graphFromEdges, topSort, stronglyConnComp, SCC(..))
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as M
import Data.Set (Set)
import qualified Data.Set as S
import Data.Time (UTCTime)
import NoG.Types

lineage :: CommitGraph -> ProjectId -> CommitId -> [CommitId]
lineage nodes q k = k : maybe [] (lineage nodes q) (M.lookup k nodes >>= M.lookup q . previous)

orderedHistory :: CommitGraph -> Map ProjectId CommitId -> [CommitId]
orderedHistory nodes refs =
  [k | v <- reverse (topSort dag), let (k,_,_) = decode v, S.member k reachable]
  where
    reachable = S.fromList (concat [lineage nodes q k | (q,k) <- M.toList refs])
    edges = [(k,k,M.elems (previous c)) | (k,c) <- M.toList nodes]
    (dag, decode, _) = graphFromEdges edges

record :: CommitId -> Set ProjectId -> Frame -> String -> UTCTime -> String -> Commit
record cid updates f who time msg = Commit cid (tips f) updates next who time msg
  where next = f { tips = M.union (M.fromSet (const cid) updates) (tips f) }

validateRefs :: CommitGraph -> Map ProjectId CommitId -> Result ()
validateRefs nodes refs = forM_ (M.toList refs) $ \(p,k) ->
  require (maybe False (S.member p . changed) (M.lookup k nodes)) "Invalid history pointer"

validateGraph :: CommitGraph -> Result ()
validateGraph nodes = do
  mapM_ (validateRefs nodes . previous) nodes
  require (all acyclic (stronglyConnComp edges)) "Cycle in commit graph"
  where
    edges = [((),k,M.elems (previous c)) | (k,c) <- M.toList nodes]
    acyclic (AcyclicSCC _) = True
    acyclic _ = False

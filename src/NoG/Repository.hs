module NoG.Repository
  ( newRepo, initProject, editFile, renameProject, moveProject, commit, history, checkout, advance ) where

import Data.List (isPrefixOf)
import qualified Data.Map.Strict as M
import Data.Set (Set)
import qualified Data.Set as S
import Data.Time (UTCTime)
import NoG.Branch
import NoG.CommitGraph
import NoG.Path (validPath)
import NoG.Snapshot
import NoG.Types

newRepo :: String -> ProjectId -> String -> Result Repo
newRepo ns p label = do
  require (not (null ns)) "Empty workspace identifier"
  let r = Repo p ns 0 (Snapshot (M.singleton p (Project Nothing label)) M.empty)
            (Frame empty M.empty) M.empty M.empty (M.singleton p "main") False M.empty defaultConfig Nothing
  checked r

checked :: Repo -> Result Repo
checked r = validate (root r) (working r) >> pure r

editFile :: ProjectId -> FilePath -> Maybe Content -> Repo -> Result Repo
editFile p f value r = do
  require (M.member p (projects s) && validPath f) "Invalid file location"
  checked r { working = s { files = M.alter (const value) (p,f) (files s) } }
  where s = working r

initProject :: ProjectId -> ProjectId -> FilePath -> Repo -> Result Repo
initProject owner p label r = do
  require (M.member owner ps && M.notMember p ps) "Unknown parent or duplicate project"
  require (all (M.notMember p . projects . tree . recorded) (M.elems (graph r))) "Reused project identity"
  let promote (q,f) | q == owner && prefix `isPrefixOf` f = (p, drop (length prefix) f)
                    | otherwise = (q,f)
      remount (Project (Just q) f) = uncurry (Project . Just) (promote (q,f))
      remount t = t
  checked r { working = Snapshot (M.insert p (Project (Just owner) label) (M.map remount ps))
                                 (M.mapKeys promote (files s)) }
  where
    s = working r
    ps = projects s
    prefix = label ++ "/"

changeProject :: ProjectId -> (Project -> Project) -> Repo -> Result Repo
changeProject p fn r = do
  _ <- lookupE p (projects s)
  checked r { working = s { projects = M.adjust fn p (projects s) } }
  where s = working r

renameProject :: ProjectId -> String -> Repo -> Result Repo
renameProject p label = changeProject p (\t -> t { name = label })

moveProject :: ProjectId -> ProjectId -> Repo -> Result Repo
moveProject p owner = changeProject p (\t -> t { parent = Just owner })

commit :: ProjectId -> Scope -> String -> UTCTime -> String -> Repo -> Result Repo
commit p mode who time msg r = do
  require (not (detached r)) "Create a branch before committing from checkout"
  _ <- lookupE p (projects s)
  require (not (S.null updates)) "No changes in scope"
  advance updates (Frame snapshot (tips old)) who time msg r
  where
    old = base r
    s = working r
    before = tree old
    updates = S.filter (\q -> M.lookup q (projects s) /= M.lookup q (projects before)
                         || localFiles s q /= localFiles before q) (scopeOf r mode p)
    snapshot = combine (outside updates before) (select updates s)

-- Both scoped edits and structural transfers advance the same graph and heads.
advance :: Set ProjectId -> Frame -> String -> UTCTime -> String -> Repo -> Result Repo
advance updates source who time msg r = do
  validate (root r) (tree source)
  let cid = (workspace r, serial r + 1)
      node = record cid updates source who time msg
      frame = recorded node
      affected = S.fromList [q | u <- S.toList updates, q <- ancestors r u]
  heads <- branchFrames r frame affected
  pure r { serial = snd cid, base = frame, graph = M.insert cid node (graph r)
         , branches = M.union heads (branches r) }

history :: ProjectId -> Repo -> Result [CommitId]
history p r = do
  _ <- lookupE p (projects (working r))
  let ids = subtree (working r) p
  pure (orderedHistory (mergeParents r) (graph r) (M.restrictKeys (tips (base r)) ids))

checkout :: CommitId -> Repo -> Result Repo
checkout c r = do
  clean r
  frame <- recorded <$> lookupE c (graph r)
  checked r { working = tree frame, base = frame, detached = True, selections = M.empty
            , config = (config r) { priorPins = M.empty } }

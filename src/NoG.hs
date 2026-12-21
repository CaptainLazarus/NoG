{-# LANGUAGE DeriveGeneric #-}
module NoG
  ( ProjectId, Branch, CommitId, Result, Scope(..)
  , Project, parent, name, Snapshot, projects, files, Frame, tree, tips
  , Commit, origin, previous, changed, recorded, author, timestamp, message
  , Repo, root, workspace, serial, working, base, graph, branches, selections, detached
  , newRepo, initProject, editFile, renameProject, moveProject, filesystem, localFiles, projectPaths
  , subtree, validate, commit, history, checkout, active, branch, switch, override, inherit
  , extract, detach, attach
  ) where

import Data.Binary (Binary(..))
import GHC.Generics (Generic)
import Text.Read (readMaybe)
import Control.Monad (unless, foldM)
import Data.List (isPrefixOf, sort)
import Data.Graph (graphFromEdges, topSort)
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as M
import Data.Set (Set)
import qualified Data.Set as S
import Data.Time (UTCTime)
import System.FilePath ((</>), splitDirectories, isRelative, joinPath)

type ProjectId = String
type Branch = String
type CommitId = (String, Int)
type Result = Either String

data Project = Project { parent :: Maybe ProjectId, name :: String }
  deriving (Eq, Show, Generic)

-- Each project owns its local paths. Mounting a child changes no file keys.
data Snapshot = Snapshot
  { projects :: Map ProjectId Project
  , files :: Map (ProjectId, FilePath) String
  } deriving (Eq, Show, Generic)

data Frame = Frame { tree :: Snapshot, tips :: Map ProjectId CommitId }
  deriving (Eq, Show, Generic)

data Commit = Commit
  { origin :: CommitId, previous :: Map ProjectId CommitId
  , changed :: Set ProjectId, recorded :: Frame
  , author :: String, timestamp :: UTCTime, message :: String
  } deriving (Eq, Show, Generic)

data Repo = Repo
  { root :: ProjectId, workspace :: String, serial :: Int
  , working :: Snapshot, base :: Frame, graph :: Map CommitId Commit
  , branches :: Map (ProjectId, Branch) Frame
  , selections :: Map ProjectId Branch, detached :: Bool
  } deriving (Eq, Show, Generic)

instance Binary Project
instance Binary Snapshot
instance Binary Frame
instance Binary Repo

instance Binary Commit where
  put c = put (origin c, previous c, changed c, recorded c, author c,
               show (timestamp c), message c)
  get = do
    (o,prev,ids,f,a,t,m) <- get
    case readMaybe t of
      Nothing -> fail "Invalid timestamp"
      Just stamp -> pure (Commit o prev ids f a stamp m)

require :: Bool -> String -> Result ()
require ok err = unless ok (Left err)

lookupE :: Ord k => k -> Map k v -> Result v
lookupE k = maybe (Left "Unknown identifier") Right . M.lookup k

empty :: Snapshot
empty = Snapshot M.empty M.empty

newRepo :: String -> ProjectId -> String -> Result Repo
newRepo ns p label = do
  require (not (null ns)) "Empty workspace identifier"
  let r = Repo p ns 0 (Snapshot (M.singleton p (Project Nothing label)) M.empty)
            (Frame empty M.empty) M.empty M.empty (M.singleton p "main") False
  checked r

subtree :: Snapshot -> ProjectId -> Set ProjectId
subtree s p = S.filter (under S.empty) (M.keysSet (projects s))
  where
    under seen q
      | q == p = True
      | S.member q seen = False
      | otherwise = maybe False (under (S.insert q seen)) (M.lookup q (projects s) >>= parent)

validPath :: FilePath -> Bool
validPath path = isRelative path && not (null path) && joinPath parts == path
  && all (\x -> x /= "." && x /= ".." && '/' `notElem` x && '\0' `notElem` x) parts
  where parts = splitDirectories path

validate :: ProjectId -> Snapshot -> Result ()
validate top s = do
  t <- lookupE top ps
  require (parent t == Nothing && subtree s top == M.keysSet ps) "Invalid hierarchy"
  require (all (not . null) (M.keys ps) && all validPath (M.elems mounts)) "Invalid project"
  require (all (\((p,f),_) -> M.member p ps && validPath f) (M.toList (files s))) "Invalid file"
  require (and [a /= b && not (a `isPrefixOf` b || b `isPrefixOf` a)
               | (a,b) <- zip ordered (drop 1 ordered)]) "File or project path collision"
  where
    ps = projects s
    ordered = sort paths
    mounts = M.map name ps
    paths = [[q] ++ splitDirectories f | (q,f) <- M.keys (files s)]
         ++ [[q] ++ splitDirectories f | Project (Just q) f <- M.elems ps]

checked :: Repo -> Result Repo
checked r = validate (root r) (working r) >> pure r

localFiles :: Snapshot -> ProjectId -> Map FilePath String
localFiles s p = M.fromList [(f,v) | ((q,f),v) <- M.toList (files s), p == q]

projectPaths :: Snapshot -> Map ProjectId FilePath
projectPaths s = M.mapWithKey (\p _ -> path p) (projects s)
  where
    path p = case M.lookup p (projects s) of
      Just (Project (Just q) label) -> path q </> label
      _ -> ""

filesystem :: Snapshot -> Map FilePath String
filesystem s = M.fromList [(paths M.! p </> f,v) | ((p,f),v) <- M.toList (files s)]
  where paths = projectPaths s

editFile :: ProjectId -> FilePath -> Maybe String -> Repo -> Result Repo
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

data Scope = Inherited | All deriving (Eq, Show, Generic)

select :: Set ProjectId -> Snapshot -> Snapshot
select ids s = Snapshot (M.restrictKeys (projects s) ids)
                        (M.filterWithKey (\(p,_) _ -> S.member p ids) (files s))

combine :: Snapshot -> Snapshot -> Snapshot
combine a b = Snapshot (M.union (projects a) (projects b)) (M.union (files a) (files b))

outside :: Set ProjectId -> Snapshot -> Snapshot
outside ids s = select (M.keysSet (projects s) S.\\ ids) s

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

commit :: ProjectId -> Scope -> String -> UTCTime -> String -> Repo -> Result Repo
commit p mode who time msg r = do
  require (not (detached r)) "Create a branch before committing from checkout"
  _ <- lookupE p (projects s)
  require (not (S.null updates)) "No changes in scope"
  validate (root r) snapshot
  let cid = (workspace r, serial r + 1)
      frame = Frame snapshot (M.union (M.fromSet (const cid) updates) (tips old))
      node = Commit cid (tips old) updates frame who time msg
      affected = S.fromList [q | u <- S.toList updates, q <- ancestors r u]
  heads <- branchFrames r frame affected
  pure r { serial = snd cid, base = frame, graph = M.insert cid node (graph r)
         , branches = M.union heads (branches r) }
  where
    old = base r
    s = working r
    before = tree old
    updates = S.filter (\q -> M.lookup q (projects s) /= M.lookup q (projects before)
                         || localFiles s q /= localFiles before q) (scopeOf r mode p)
    snapshot = combine (outside updates before) (select updates s)

history :: ProjectId -> Repo -> Result [CommitId]
history p r = do
  _ <- lookupE p (projects (working r))
  let follow q refs = case M.lookup q refs of
        Nothing -> []
        Just c -> c : follow q (previous (graph r M.! c))
      reachable = S.fromList (concatMap (\q -> follow q (tips (base r))) ids)
      edges = [(k,k,M.elems (previous c)) | (k,c) <- M.toList (graph r)]
      (dag, decode, _) = graphFromEdges edges
  pure [k | v <- reverse (topSort dag), let (k,_,_) = decode v, S.member k reachable]
  where ids = S.toList (subtree (working r) p)

clean :: Repo -> Result ()
clean r = require (working r == tree (base r)) "Commit pending edits first"

checkout :: CommitId -> Repo -> Result Repo
checkout c r = do
  clean r
  frame <- recorded <$> lookupE c (graph r)
  checked r { working = tree frame, base = frame, detached = True, selections = M.empty }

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
  checked next { branches = M.union (branches r) created }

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

-- Extract the current membership, projecting shared commits once per workspace.
extract :: String -> ProjectId -> Repo -> Result Repo
extract ns p r = do
  clean r
  require (not (null ns) && ns /= workspace r && all ((/= ns) . fst) (M.keys (graph r)))
          "Use a fresh workspace identifier"
  t <- lookupE p (projects s)
  let ids = subtree s p
      relevant = M.filter (not . S.disjoint ids . changed) (graph r)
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
      frame = projectFrame (base r)
      heads = M.map projectFrame (M.filterWithKey (\(q,_) _ -> S.member q ids) (branches r))
      b = active r p
  mapM_ (validate p . tree . recorded) nodes
  checked (Repo p ns (M.size nodes) (tree frame) frame nodes (M.insert (p,b) frame heads)
               (M.insert p b (M.restrictKeys (selections r) ids)) False)
  where s = working r

-- Record a structural change even if the owner's own file contents are identical.
structure :: ProjectId -> String -> UTCTime -> String -> Frame -> Repo -> Result Repo
structure owner who time msg f r = do
  require (not (detached r)) "Select a branch first"
  let cid = (workspace r,serial r + 1)
      frame = f { tips = M.insert owner cid (tips f) }
      node = Commit cid (tips f) (S.singleton owner) frame who time msg
  heads <- branchFrames r frame (S.fromList (ancestors r owner))
  checked r { working = tree f, base = frame, serial = snd cid
            , graph = M.insert cid node (graph r), branches = M.union heads (branches r)
            , selections = M.restrictKeys (selections r) (M.keysSet (projects (tree f))) }

detach :: String -> ProjectId -> String -> UTCTime -> Repo -> Result (Repo, Repo)
detach ns p who time r = do
  child <- extract ns p r
  t <- lookupE p (projects (working r))
  owner <- maybe (Left "Cannot detach root") Right (parent t)
  let ids = subtree (working r) p
      rest = Frame (outside ids (working r)) (M.withoutKeys (tips (base r)) ids)
  remaining <- structure owner who time ("Detach " ++ p) rest r
  pure (remaining,child)

attach :: ProjectId -> Repo -> String -> UTCTime -> Repo -> Result Repo
attach owner child who time r = do
  clean child
  clean r
  _ <- lookupE owner (projects (working r))
  require (workspace child /= workspace r) "Workspace collision"
  let p = root child
      ids = M.keysSet (projects (working child))
      existing = subtree (working r) p
      known = M.fromList [((q,origin c),k) | (k,c) <- M.toList (graph r), q <- S.toList (changed c)]
      resolve q k = case M.lookup k (graph child) of
        Just c -> M.findWithDefault k (q,origin c) known
        Nothing -> k
      refs = M.mapWithKey resolve
      follows q k = case M.lookup k (graph child) of
        Nothing -> []
        Just c -> resolve q k : maybe [] (follows q) (M.lookup q (previous c))
      compatible q = case M.lookup q (tips (base r)) of
        Nothing -> True
        Just k -> maybe False (elem k . follows q) (M.lookup q (tips (base child)))
  let sameChange q c k =
        let ours = tree (recorded (graph r M.! k))
            theirs = tree (recorded c)
        in localFiles ours q == localFiles theirs q &&
           fmap name (M.lookup q (projects ours)) == fmap name (M.lookup q (projects theirs))
  require (and [sameChange q c k | c <- M.elems (graph child), q <- S.toList (changed c),
                 Just k <- [M.lookup (q,origin c) known]]) "Conflicting origin"
  require (all compatible (S.toList existing)) "Divergent project histories"
  require (S.disjoint ids (M.keysSet (projects (working r)) S.\\ existing)) "Duplicate identity"
  let rest = Frame (outside existing (working r)) (M.withoutKeys (tips (base r)) existing)
      mount f =
        let sub = tree f
            mounted = sub { projects = M.adjust (\a -> a { parent = Just owner }) p (projects sub) }
        in Frame (combine (tree rest) mounted) (M.union (tips rest) (refs (tips f)))
      imported = M.map (\c -> c { previous = refs (previous c), recorded = mount (recorded c) })
                 (M.filter (\c -> any (\q -> M.notMember (q,origin c) known) (changed c)) (graph child))
      frame = mount (base child)
      heads = M.map mount (branches child)
  require (M.null (M.intersection imported (graph r))) "Commit identity collision"
  mapM_ (validate (root r) . tree . recorded) imported
  let childPins = if active child p == active r owner
                  then M.delete p (selections child) else selections child
      joined = r { graph = M.union imported (graph r), branches = M.union heads (branches r)
                 , selections = M.union childPins (selections r) }
  structure owner who time ("Attach " ++ p) frame joined

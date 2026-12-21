module NoG where

import Control.Monad (unless, foldM)
import Data.List (isPrefixOf, tails)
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
  deriving (Eq, Show)

-- Each project owns its local paths. Mounting a child changes no file keys.
data Snapshot = Snapshot
  { projects :: Map ProjectId Project
  , files :: Map (ProjectId, FilePath) String
  } deriving (Eq, Show)

data Frame = Frame { tree :: Snapshot, tips :: Map ProjectId CommitId }
  deriving (Eq, Show)

data Commit = Commit
  { origin :: CommitId, previous :: Map ProjectId CommitId
  , changed :: Set ProjectId, recorded :: Frame
  , author :: String, timestamp :: UTCTime, message :: String
  } deriving (Eq, Show)

data Repo = Repo
  { root :: ProjectId, workspace :: String, serial :: Int
  , working :: Snapshot, base :: Frame, graph :: Map CommitId Commit
  , branches :: Map (ProjectId, Branch) Frame
  , selections :: Map ProjectId Branch, detached :: Bool
  } deriving (Eq, Show)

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
               | a:rest <- tails paths, b <- rest]) "File or project path collision"
  where
    ps = projects s
    mounts = M.map name ps
    paths = [[q] ++ splitDirectories f | (q,f) <- M.keys (files s)]
         ++ [[q] ++ splitDirectories f | Project (Just q) f <- M.elems ps]

checked :: Repo -> Result Repo
checked r = validate (root r) (working r) >> pure r

localFiles :: Snapshot -> ProjectId -> Map FilePath String
localFiles s p = M.fromList [(f,v) | ((q,f),v) <- M.toList (files s), p == q]

filesystem :: Snapshot -> Map FilePath String
filesystem s = M.fromList [(path p </> f,v) | ((p,f),v) <- M.toList (files s)]
  where
    path p = case M.lookup p (projects s) of
      Just (Project (Just q) label) -> path q </> label
      _ -> ""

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

data Scope = Inherited | All deriving (Eq, Show)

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
      heads = M.fromList [((q,active r q),frame) | u <- S.toList updates, q <- ancestors r u]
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
  pure (S.toList reachable)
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

module NoG where

import Control.Monad (unless)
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

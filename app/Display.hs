module Display (StatusMode(..), status, statusWithChanges, addSummary, projectsView, logView, branchView, commitId, location) where

import Control.Monad (forM_, when)
import Data.List (intercalate, sortOn)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import System.FilePath ((</>))
import Data.Time (formatTime, defaultTimeLocale)
import NoG
import Paths (owner, scan)

commitId :: CommitId -> String
commitId (ns,n) = ns ++ ":" ++ show n

location :: Repo -> ProjectId -> String
location r p = case projectPaths (working r) M.! p of
  "" -> "."
  path -> path

selection :: Repo -> ProjectId -> String
selection r p
  | detached r = "detached"
  | otherwise = active r p ++ if p /= root r && M.member p (selections r) then " (pinned)" else ""

projectsView :: Repo -> IO ()
projectsView r = forM_ (sortOn snd (M.toList (projectPaths (working r)))) $ \(p,_) ->
  putStrLn (location r p ++ "  [" ++ selection r p ++ "]")

branchView :: Repo -> ProjectId -> IO ()
branchView r p = do
  let names = S.fromList [b | (q,b) <- M.keys (branches r), q == p]
  when (detached r) (putStrLn "* detached")
  forM_ (if detached r then names else S.insert (active r p) names) $ \b ->
    putStrLn ((if not (detached r) && b == active r p then "* " else "  ") ++ b)

logView :: Repo -> [CommitId] -> IO ()
logView r ids = do
  when (null ids) (putStrLn "No commits yet.")
  forM_ (reverse ids) $ \k -> do
    let c = graph r M.! k
    putStrLn (commitId k ++ "  " ++ message c)
    putStrLn ("  " ++ author c ++ "  " ++ formatTime defaultTimeLocale "%F %T UTC" (timestamp c))

addSummary :: [(ProjectId, FilePath)] -> String
addSummary [] = "No new files to track."
addSummary entries = "Tracked " ++ count (length entries) "file" ++ " across " ++
  count (S.size (S.fromList (map fst entries))) "project"
  where count n noun = show n ++ " " ++ noun ++ if n == 1 then "" else "s"

data StatusMode = Summary | Details | Porcelain deriving (Eq)

status :: StatusMode -> FilePath -> Repo -> ProjectId -> IO ()
status mode dir r p = statusWithChanges mode dir r p S.empty

statusWithChanges :: StatusMode -> FilePath -> Repo -> ProjectId
                  -> S.Set (ProjectId,FilePath) -> IO ()
statusWithChanges mode dir r p dirty = do
  let before = tree (base r)
      after = working r
      ids = subtree after p
      paths = projectPaths after
      prior = projectPaths before
      mounts = sortOn snd (M.toList (M.restrictKeys paths ids))
      label "" = "."
      label path = path
      structure q path = case M.lookup q prior of
        Nothing -> ["new project"]
        Just prev -> ["moved from " ++ prev | prev /= path]
      -- Compare local file keys so moving a project doesn't count every
      -- file in it as both a deletion and an addition.
      old = files before
      new = files after
      tracked = [(q,flag,paths M.! q </> f)
                | key@(q,f) <- S.toList (M.keysSet old <> M.keysSet new), S.member q ids
                , let a = M.lookup key old, let b = M.lookup key new
                , S.member key dirty || a /= b
                , let flag = case (a,b) of
                        (Nothing,_) -> 'A'
                        (_,Nothing) -> 'D'
                        _ -> 'M']
      known = S.fromList [paths M.! q </> f | (q,f) <- M.keys new, S.member q ids]
  entries <- scan (mode /= Porcelain) dir (paths M.! p)
  let changes = tracked ++ [(fst (owner r path),'?',path) | path <- entries, S.notMember path known]
      counts = M.fromListWith (+) [((q,flag),1::Int) | (q,flag,_) <- changes]
      summary q path = case structure q path ++ totals of
        [] -> "clean"
        items -> intercalate ", " items
        where totals = [show n ++ " " ++ word
                       | (flag,word) <- [('A',"added"),('M',"modified"),('D',"deleted"),('?',"untracked")]
                       , Just n <- [M.lookup (q,flag) counts]]
      rows prefix format = forM_ (sortOn (\(_,_,path) -> path) changes) $ \(_,flag,path) ->
        putStrLn (prefix ++ [flag] ++ "  " ++ format path)
  case mode of
    Summary -> forM_ mounts $ \(q,path) ->
      putStrLn (label path ++ "  [" ++ selection r q ++ "]  " ++ summary q path)
    Details -> do
      putStrLn ("Project " ++ location r p ++ "  [" ++ selection r p ++ "]")
      forM_ mounts $ \(q,path) -> forM_ (structure q path) $ \change ->
        putStrLn ("  " ++ label path ++ "  " ++ change)
      rows "  " id
      when (null changes && all (\(q,path) -> null (structure q path)) mounts)
        (putStrLn "Tracked files and projects are clean.")
    Porcelain -> do
      forM_ mounts $ \(q,path) -> case M.lookup q prior of
        Nothing -> putStrLn ("N  " ++ escape (label path))
        Just prev -> when (prev /= path) (putStrLn ("R  " ++ escape prev ++ "\t" ++ escape path))
      rows "" escape
  where
    escape = concatMap encode
    encode '\\' = "\\\\"
    encode '\n' = "\\n"
    encode '\r' = "\\r"
    encode '\t' = "\\t"
    encode c = [c]

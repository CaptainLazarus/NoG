module Display (status, projectsView, logView, branchView, commitId, location) where

import Control.Monad (forM_, unless, when)
import Data.List (sortOn)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import System.FilePath ((</>))
import Data.Time (formatTime, defaultTimeLocale)
import NoG
import Paths (scan)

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

status :: FilePath -> Repo -> ProjectId -> IO ()
status dir r p = do
  putStrLn ("Project " ++ location r p ++ "  [" ++ selection r p ++ "]")
  let before = tree (base r)
      after = working r
      ids = subtree after p
      paths = projectPaths after
      prior = projectPaths before
      old = scopedFiles before ids
      new = scopedFiles after ids
      scopedPaths = M.filterWithKey (\q _ -> S.member q ids) paths
      mount = M.findWithDefault "" p paths
  forM_ (M.toList scopedPaths) $ \(q,path) -> case M.lookup q prior of
    Nothing -> putStrLn ("  new project  " ++ location r q)
    Just prev -> when (prev /= path) (putStrLn ("  moved project  " ++ prev ++ " -> " ++ path))
  forM_ (M.keysSet old <> M.keysSet new) $ \path -> do
    let a = M.lookup path old
        b = M.lookup path new
        flag = case (a,b) of
          (Nothing,_) -> "A"
          (_,Nothing) -> "D"
          _ -> "M"
    when (a /= b) (putStrLn ("  " ++ flag ++ "  " ++ path))
  when (old == new && all (\(q,path) -> M.lookup q prior == Just path) (M.toList scopedPaths))
    (putStrLn "Tracked files and projects are clean.")
  entries <- scan dir mount
  forM_ entries $ \path -> unless (M.member path new) (putStrLn ("  ?  " ++ path))

scopedFiles :: Snapshot -> S.Set ProjectId -> M.Map FilePath String
scopedFiles snap ids =
  M.fromList [(paths M.! q </> f,v) | ((q,f),v) <- M.toList
    (M.filterWithKey (\(q,_) _ -> S.member q ids) (files snap))]
  where paths = projectPaths snap

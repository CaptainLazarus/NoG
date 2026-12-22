module Main where

import Control.Monad (unless, when, void)
import Data.Char (isSpace)
import Data.List (stripPrefix)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Data.Time (getCurrentTime)
import Display
import Git (discoverGit, convert)
import NoG
import NoG.Workspace
import Paths
import System.Directory (getCurrentDirectory)
import System.Environment (getArgs, lookupEnv)
import System.Exit (die)
import System.FilePath
import System.IO.Error (catchIOError, isUserError, ioeGetErrorString)
import System.Posix.User (getEffectiveUserName)
import Text.Read (readMaybe)

usage :: String
usage = unlines
  [ "NoG  |  Version control for nested projects"
  , ""
  , "  nog discover DIR             Find Git worktrees recursively"
  , "  nog import git DIR [--recursive] (--dry-run | --output NEW_DIR)"
  , "  nog export git DIR (--dry-run | --output NEW_DIR)"
  , "    add --separate [--depth N | --all] [--root] for one Git repo per project"
  , "  nog init [DIR]               Create a workspace or nested project"
  , "  nog add PATH...              Track files or directories recursively"
  , "  nog status                   Show workspace changes (A, M, D, ? untracked)"
  , "  nog projects                 List project paths, branches and pins"
  , "  nog commit [--all] -m MSG    Commit this project and inherited children"
  , "  nog log                      Show this subtree's history"
  , "  nog checkout ID              Restore a whole snapshot (ID from log)"
  , "  nog branch [NAME]            List branches or create and switch"
  , "  nog switch NAME              Switch or create a branch, pinning a child"
  , "  nog inherit                  Resume the parent branch"
  , "  nog rename NAME              Rename this child project"
  , "  nog move PARENT              Move this child under another project"
  , "  nog extract DEST             Copy this subtree to a new workspace"
  , "  nog detach DEST              Export this child and record its removal"
  , "  nog attach SOURCE            Mount a clean independent workspace here"
  , ""
  , "Use nog -p PATH COMMAND to select a project from the workspace."
  , "Paths are relative to the current directory. --all includes pinned children."
  , "New files need add. Later edits and deletions are picked up automatically."
  ]

main :: IO ()
main = catchIOError (getArgs >>= dispatch) $ \e ->
  problem (if isUserError e then ioeGetErrorString e else show e)

problem :: String -> IO a
problem msg = die ("nog: " ++ msg)

run :: Result a -> IO a
run = either (problem . tidy) pure
  where
    tidy err = case stripPrefix "user error (" err of
      Just rest | not (null rest) && last rest == ')' -> init rest
      _ -> err

dispatch :: [String] -> IO ()
dispatch [] = putStr usage
dispatch [arg] | arg `elem` ["help","--help","-h"] = putStr usage
dispatch ["--version"] = putStrLn "nog 0.1.0.5"
dispatch ["discover",dir] = discoverGit dir
dispatch ("import":"git":dir:opts) = convert True dir opts
dispatch ("export":"git":dir:opts) = convert False dir opts
dispatch ["init"] = initialize "."
dispatch ["init",path] = initialize path
dispatch ("-p":path:args) = workspaceCommand (Just path) args
dispatch args = workspaceCommand Nothing args

initialize :: FilePath -> IO ()
initialize path = do
  target <- absolute path
  when (any (`elem` [".nog",".git"]) (splitDirectories target)) (problem "Reserved metadata path")
  existing <- discover target
  ident <- fresh
  case existing of
    Nothing -> do
      ns <- fresh
      _ <- initWorkspace target ns ident (takeFileName target) >>= run
      putStrLn ("Initialized workspace " ++ target)
    Just dir -> do
      rel <- relative dir target
      _ <- updateWorkspace dir (\r -> do
        let (q,label) = owner r rel
        when (null label) (Left "Project already initialized")
        initProject q ident label r) >>= run
      putStrLn ("Created project " ++ rel ++ ". Commit from the parent to record it.")

parseCommit :: [String] -> IO (Scope,String)
parseCommit ["-m",msg] | any (not . isSpace) msg = pure (Inherited,msg)
parseCommit ["--all","-m",msg] | any (not . isSpace) msg = pure (All,msg)
parseCommit ["-m",msg,"--all"] = parseCommit ["--all","-m",msg]
parseCommit _ = problem "Usage: nog commit [--all] -m MESSAGE"

parseId :: Repo -> String -> IO CommitId
parseId r arg = case [k | k <- M.keys (graph r), commitId k == arg] of
  [k] -> pure k
  _ -> case readMaybe arg of
    Just n | M.member (workspace r,n) (graph r) -> pure (workspace r,n)
    _ -> problem "Unknown commit. Use an ID from nog log."

workspaceCommand :: Maybe FilePath -> [String] -> IO ()
workspaceCommand target args = do
  cwd <- getCurrentDirectory
  dir <- discover cwd >>= maybe (problem "No workspace here. Run nog init first.") pure
  r <- openWorkspace dir >>= run
  p <- case target of
    Nothing -> fst . owner r <$> relative dir cwd
    Just path -> relative dir path >>= project r
  now <- getCurrentTime
  who <- lookupEnv "NOG_AUTHOR" >>= maybe getEffectiveUserName pure
  let update op = updateWorkspace dir (\current ->
        if current == r then op current else Left "Workspace changed. Retry the command.") >>= run
      saved next = putStrLn ("Recorded " ++ commitId (workspace next,serial next))
      select op = update op >>= projectsView
      export remove dest = do
        out <- absolute dest
        enclosing <- discover out
        unless (enclosing == Nothing) (problem "Choose a new destination outside existing workspaces.")
        ns <- fresh
        child <- run (if remove then snd <$> detach ns p who now r else extract ns p r)
        _ <- exportWorkspace out child >>= run
        putStrLn ("Exported to " ++ out)
        when remove (update (fmap fst . detach ns p who now) >>= saved)
  case args of
    ["status"] -> status dir r p
    ["projects"] -> projectsView r
    "add":paths | not (null paths) -> do
      let collect path = do
            rel <- relative dir path
            candidates <- scan dir rel
            when (null candidates) (problem ("No eligible files in " ++ path))
            pure candidates
      entries <- S.toList . S.fromList . concat <$> mapM collect paths
      _ <- trackFiles dir (map (owner r) entries) >>= run
      mapM_ (putStrLn . ("Tracked " ++)) entries
    "commit":opts -> do
      (scope,msg) <- parseCommit opts
      when (M.null (graph r) && p /= root r) (problem "Make the first commit from the root project.")
      update (commit p scope who now msg) >>= saved
    ["log"] -> run (history p r) >>= logView r
    ["checkout",arg] -> do
      k <- parseId r arg
      void (update (checkout k))
      putStrLn ("Checked out " ++ commitId k ++ " (detached). Use nog branch NAME or nog switch main.")
    ["branch"] -> branchView r p
    ["branch",b] -> select (branch p b)
    ["switch",b] -> select (switch p b)
    ["inherit"] -> select (inherit p)
    ["rename",label] -> do
      when (p == root r || takeFileName label /= label) (problem "Specify a child and a single new name.")
      select (renameProject p label)
    ["move",dest] -> do
      q <- relative dir dest >>= project r
      select (moveProject p q)
    ["extract",dest] -> export False dest
    ["detach",dest] -> export True dest
    ["attach",src] -> do
      source <- absolute src
      child <- openWorkspace source >>= run
      update (attach p child who now) >>= saved
    _ -> problem "Unknown command or arguments. See nog --help."

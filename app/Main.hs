module Main where

import Control.Monad (unless, when, void)
import Data.Char (isSpace)
import Data.List (stripPrefix)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Data.Time (getCurrentTime)
import Config
import Display
import Git (discoverGit, Conversion(..), convert)
import Git.Sync (sync)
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
  , "  nog import git DIR [-r] (-n | -o NEW_DIR)"
  , "  nog export git DIR (-n | -o NEW_DIR)"
  , "    add -s [-D N | -a] [-R] for one Git repo per project (supports -p PATH)"
  , "    add --with-recovery to a complete separate export for standalone recovery"
  , "  nog sync git EXPORT [--base WORKSPACE] (-n | -o NEW_DIR)"
  , "  nog init [DIR]               Create a workspace or nested project"
  , "  nog add [-q | --quiet] PATH... Track files or directories recursively"
  , "  nog status                   Summarize each project (-d/--details or -P/--porcelain)"
  , "  nog projects                 List project paths, branches and pins"
  , "  nog commit [-a] -m MSG      Commit this project and inherited children"
  , "  nog log                      Show this subtree's history"
  , "  nog checkout ID              Restore a whole snapshot (ID from log)"
  , "  nog config [list|get|set|unset]  Manage branch policies and transfer defaults"
  , "  nog branch [NAME]            List branches or create and switch"
  , "  nog switch NAME              Switch or create a branch, pinning a child"
  , "  nog inherit                  Resume the parent branch"
  , "  nog rename NAME              Rename this child project"
  , "  nog move PARENT              Move this child under another project"
  , "  Transfers accept --pins auto|preserve|inherit"
  , "  nog extract DEST             Copy this subtree to a new workspace"
  , "  nog detach DEST              Export this child and record its removal"
  , "  nog attach SOURCE            Mount a clean independent workspace here"
  , ""
  , "Use nog -p PATH COMMAND to select a project from the workspace."
  , "Paths are relative to the current directory. --all includes pinned children."
  , "Bash completion suggests project branches for switch and policy targets."
  , "New files need add. Later edits and deletions are picked up automatically."
  ]

commandUsage :: String -> String
commandUsage command = case command of
  "discover" -> unlines
    [ "Usage: nog discover DIR"
    , "Find Git worktrees recursively and report their branches and pending edits."
    , "This command is read-only. Git submodules and nested NoG workspaces are skipped."
    ]
  "import" -> importHelp
  "export" -> exportHelp
  "sync" -> unlines
    [ "Usage: nog sync git EXPORT [--base WORKSPACE] (-n | --dry-run | -o NEW_DIR | --output NEW_DIR)"
    , "Bring changes from a separate Git export into a fresh NoG workspace."
    , "  --base WORKSPACE  clean, selected source workspace or previous sync result"
    , "Omit --base to restore a verified --with-recovery archive before syncing."
    , "  -n, --dry-run     check histories and pending edits without writing files"
    , "  -o, --output DIR  verify and publish a new copy, leaving both inputs intact"
    , "Divergent branches stop sync. Resolve them in Git before retrying."
    ]
  "init" -> "Usage: nog init [DIR]\nCreate a NoG workspace or nested project.\n"
  "add" -> unlines
    [ "Usage: nog add [-q | --quiet] [--] PATH..."
    , "Track files recursively and summarize newly tracked files and projects."
    , "  -q, --quiet       suppress the summary, keeping errors visible"
    , "  --                treat remaining arguments as paths"
    ]
  "status" -> unlines
    [ "Usage: nog status [-d | --details | -P | --porcelain]"
    , "Show counts for the selected project and each descendant."
    , "  -d, --details     list individual files and project changes"
    , "  -P, --porcelain   print changes only, one record per line for scripts"
    , "A added, M modified, D deleted, ? untracked, N new project, R moved project"
    ]
  "projects" -> "Usage: nog projects\nList project paths, branches, and pins.\n"
  "commit" -> "Usage: nog commit [-a | --all] -m MESSAGE\nCommit this project, optionally including pinned children.\n"
  "log" -> "Usage: nog log\nShow the selected project's history.\n"
  "checkout" -> "Usage: nog checkout ID\nRestore a whole snapshot by commit ID.\n"
  "config" -> configUsage
  "branch" -> "Usage: nog branch [NAME]\nList branches, or create and switch to NAME.\n"
  "switch" -> "Usage: nog switch NAME\nSwitch or create a branch. Root switches apply workspace policies. Child switches pin the child.\n"
  "inherit" -> "Usage: nog inherit\nResume inheriting the parent project's branch.\n"
  "rename" -> "Usage: nog rename NAME\nRename the selected child project.\n"
  "move" -> "Usage: nog move PARENT\nMove the selected child project under PARENT.\n"
  "extract" -> "Usage: nog extract DEST [--pins auto|preserve|inherit]\nCopy the selected subtree to a fresh workspace.\n"
  "detach" -> "Usage: nog detach DEST [--pins auto|preserve|inherit]\nExport the selected child and record its removal here.\n"
  "attach" -> "Usage: nog attach SOURCE [--pins auto|preserve|inherit]\nMount a clean independent workspace as the selected child.\n"
  _ -> usage

importHelp :: String
importHelp = unlines
  [ "Usage: nog import git DIR [-r | --recursive] (-n | --dry-run | -o NEW_DIR | --output NEW_DIR)"
  , "Import one Git worktree, or discover nested worktrees with --recursive."
  , "  -r, --recursive   include Git repositories below DIR"
  , "  -n, --dry-run     inspect and validate without creating output"
  , "  -o, --output DIR  create a fresh NoG workspace at DIR"
  , "Git submodules (mode 160000) are skipped and remain separate repositories."
  ]

exportHelp :: String
exportHelp = unlines
  [ "Usage: nog export git DIR [-s | --separate] [-D N | -a | --all] [-R | --root]"
  , "       (-n | --dry-run | -o NEW_DIR | --output NEW_DIR)"
  , "       nog -p PATH export git DIR --separate [OPTIONS]"
  , "Export a clean NoG workspace as one Git repository."
  , "  -s, --separate    create one Git repository per selected project"
  , "  -D, --depth N     include N project levels below the anchor (default 1)"
  , "  -a, --all         with --separate, include all descendants"
  , "  -R, --root        with --separate, include the anchor project itself"
  , "  --with-recovery   archive full NoG history and Git conversion metadata"
  , "                    requires the workspace root and all projects (-s -R -a)"
  , "  -n, --dry-run     validate without creating output"
  , "  -o, --output DIR  publish into a fresh destination directory"
  , "The anchor defaults to the current project, or the root outside DIR."
  , "Use -p before export to select a project in DIR relative to the current directory."
  , "Finite depths list omitted descendants. Use --root --depth 0 for the anchor alone."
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
dispatch ["--version"] = putStrLn "nog 0.3.1"
dispatch [command,"--help"] = putStr (commandUsage command)
dispatch [command,"-h"] = putStr (commandUsage command)
dispatch [command,"git","--help"] | command `elem` ["import","export","sync"] =
  putStr (commandUsage command)
dispatch [command,"git","-h"] | command `elem` ["import","export","sync"] =
  putStr (commandUsage command)
dispatch ["discover",dir] = discoverGit dir
dispatch ("sync":"git":dir:opts) = sync dir opts
dispatch ("import":"git":dir:opts) = convert Import dir opts
dispatch ("export":"git":dir:opts) = convert (Export Nothing) dir opts
dispatch ("-p":_:"export":args) | args `elem` [["--help"],["-h"],["git","--help"],["git","-h"]] =
  putStr exportHelp
dispatch ("-p":path:"export":"git":dir:opts) = convert (Export (Just path)) dir opts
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
parseCommit [allOpt,"-m",msg]
  | allOpt `elem` ["--all", "-a"] && any (not . isSpace) msg = pure (All,msg)
parseCommit ["-m",msg,allOpt]
  | allOpt `elem` ["--all", "-a"] = parseCommit [allOpt,"-m",msg]
parseCommit _ = problem "Usage: nog commit [-a | --all] -m MESSAGE"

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
  (r,dirty) <- case args of
    "status":_ -> inspectWorkspaceStatus dir >>= run
    _ -> do
      let load = case args of
            ["--complete",_] -> inspectWorkspaceMetadata
            _ -> openWorkspace
      repo <- load dir >>= run
      pure (repo,S.empty)
  p <- case target of
    Nothing -> fst . owner r <$> relative dir cwd
    Just path -> relative dir path >>= project r
  now <- getCurrentTime
  who <- lookupEnv "NOG_AUTHOR" >>= maybe getEffectiveUserName pure
  let update op = updateWorkspace dir (\current ->
        if current == r then op current else Left "Workspace changed. Retry the command.") >>= run
      saved next = putStrLn ("Recorded " ++ commitId (workspace next,serial next))
      select op = update op >>= projectsView
      export mode remove dest = do
        out <- absolute dest
        enclosing <- discover out
        unless (enclosing == Nothing) (problem "Choose a new destination outside existing workspaces.")
        ns <- fresh
        child <- run (if remove then snd <$> detachWithPins mode ns p who now r else extractWithPins mode ns p r)
        _ <- exportWorkspace out child >>= run
        putStrLn ("Exported to " ++ out)
        when remove (update (fmap fst . detachWithPins mode ns p who now) >>= saved)
  case args of
    ["--complete",context] -> completeBranches context r p
    ["status"] -> statusWithChanges Summary dir r p dirty
    ["status","--details"] -> statusWithChanges Details dir r p dirty
    ["status","-d"] -> statusWithChanges Details dir r p dirty
    ["status","--porcelain"] -> statusWithChanges Porcelain dir r p dirty
    ["status","-P"] -> statusWithChanges Porcelain dir r p dirty
    "status":_ -> problem (commandUsage "status")
    ["projects"] -> projectsView r
    "add":opts -> do
      let (options,literal) = break (== "--") opts
          isQuiet arg = arg == "--quiet" || arg == "-q"
          quiet = any isQuiet options
          paths = filter (not . isQuiet) options ++ drop 1 literal
          collect path = do
            rel <- relative dir path
            candidates <- scan (not quiet) dir rel
            when (null candidates) (problem ("No eligible files in " ++ path))
            pure candidates
      when (null paths) (problem (commandUsage "add"))
      entries <- S.toList . S.fromList . concat <$> mapM collect paths
      let keys = map (owner r) entries
      _ <- trackFiles dir keys >>= run
      unless quiet (putStrLn (addSummary (filter (\key -> M.notMember key (files (working r))) keys)))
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
    "config":opts -> configCommand dir r update opts
    cmd:opts | cmd `elem` ["extract","detach","attach"] -> do
      (mode,path) <- transferArgs (pinMode (config r)) (commandUsage cmd) opts
      if cmd == "attach" then do
        source <- absolute path
        child <- inspectWorkspace source >>= run
        update (attachWithPins mode p child who now) >>= saved
      else export mode (cmd == "detach") path
    _ -> problem "Unknown command or arguments. See nog --help."

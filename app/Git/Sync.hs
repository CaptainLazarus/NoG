module Git.Sync (sync) where

import Control.Monad (forM, forM_, unless, when)
import qualified Data.ByteString as B
import qualified Data.ByteString.Lazy as L
import qualified Data.Map.Strict as M
import Git.Manifest
import Git.Metadata
import Git.Process (git, line)
import Git.Read (localRefs, readSource, trackedPaths)
import NoG
import NoG.Git (Source(..), Revision(..), manifestPath)
import NoG.GitSync
import NoG.Storage (encodeRepo)
import NoG.Workspace (inspectWorkspace, publishCopy)
import Paths (absolute, fresh)
import System.Directory hiding (Permissions)
import System.FilePath
import qualified System.Posix.Files as P

sync :: FilePath -> [String] -> IO ()
sync path args = do
  let parse Nothing out dry ("--base":dir:xs) = parse (Just dir) out dry xs
      parse src Nothing dry (flag:dir:xs) | flag `elem` ["-o","--output"] = parse src (Just dir) dry xs
      parse src out False (flag:xs) | flag `elem` ["-n","--dry-run"] = parse src out True xs
      parse (Just src) out dry [] | dry || out /= Nothing = pure (src,out,dry)
      parse _ _ _ _ = fail "Usage: nog sync git EXPORT --base WORKSPACE (-n | -o NEW_DIR)"
  (basePath,output,dry) <- parse Nothing Nothing False args
  src <- absolute path
  dir <- absolute basePath
  dest <- mapM absolute output
  forM_ dest $ \out -> do
    exists <- doesPathExist out
    parentExists <- doesDirectoryExist (takeDirectory out)
    when (exists || not parentExists || any (`elem` [".git",".nog"]) (splitDirectories out)
          || any (not . isAbsolute . (`makeRelative` out)) [src,dir])
      (fail "Choose a fresh destination outside both inputs with an existing parent")
  r <- inspectWorkspace dir >>= either fail pure
  unless (working r == tree (base r) && not (detached r))
    (fail "Select a branch and commit pending changes in the NoG base before sync")
  manifest <- readManifest src
  meta <- absolute (dir </> ".nog/git")
  metadata <- doesDirectoryExist meta >>= \exists -> if exists then listDirectory meta else pure []
  forM_ metadata $ \file -> do
    st <- P.getSymbolicLinkStatus (meta </> file)
    unless (P.isRegularFile st) (fail ("Unsupported conversion metadata: " ++ file))
  writers <- if writerFile `elem` metadata then lines <$> readFile (meta </> writerFile) else pure []
  either fail pure (checkManifest r writers manifest)
  let groups = M.fromListWith (++) [(cProjectId c,[c]) | c <- mCommits manifest]
  inputs <- forM (mProjects manifest) $ \entry -> do
    let p = pId entry
    repoDir <- absolute (src </> pPath entry)
    readUpdate repoDir entry (M.findWithDefault [] p groups)
  ns <- fresh
  let updates = map fst inputs
  (result,index) <- either fail pure (syncGit ns updates r)
  ExportModes old current <- readExportModes dir r
  let imported = M.fromList
        [ ((writer,n,p,file),mode)
        | Update (Source p _ _ _ revisions) _ _ <- updates
        , Revision h _ _ _ _ _ fileModes <- revisions
        , let (writer,n) = origin (graph result M.! (index M.! (p,h)))
        , (file,mode) <- M.toList fileModes ]
      modes = M.union imported old
      -- When the local tip wins, keep its modes except on pending additions.
      incoming = M.unions
        [ if M.lookup (p,h) index == M.lookup p (tips (base result)) then checkedOut
          else M.difference checkedOut current
        | (Update (Source p _ b refs _) _ _,checkedOut) <- inputs, Just h <- [lookup b refs] ]
      permissions = M.union incoming current
  unless (M.null (M.filter not (M.intersectionWith (==) imported old)))
    (fail "Conflicting executable mode for known Git origin")
  putStrLn ("Syncing " ++ show (length updates) ++ " projects, " ++ show (serial result) ++
            " new commits, " ++ show (sum [length edits | Update _ _ edits <- updates]) ++ " pending edits")
  case dest of
    Just out | not dry -> do
      publishCopy out $ \stage -> do
        writeCopy stage result permissions
        let target = stage </> ".nog/git"
        createDirectory target
        forM_ metadata $ \file -> unless (file `elem` ["modes",writerFile])
          (copyFile (meta </> file) (target </> file))
        writeFile (target </> writerFile) (unlines (workspace r : writers))
        writeFile (target </> "modes") (unlines [show (w,n,p,f,v) | ((w,n,p,f),v) <- M.toList modes])
        verify <- inspectWorkspace stage >>= either fail pure
        ExportModes saved actual <- readExportModes stage verify
        unless (verify == result && saved == modes &&
                all (\(key,v) -> M.findWithDefault "100644" key permissions == v) (M.toList actual))
          (fail "Synchronized workspace verification failed")
      putStrLn ("Created " ++ out)
    _ -> putStrLn "Dry run complete. No files written."
  where writerFile = "sync-writers"

type Permissions = M.Map (ProjectId,FilePath) String

readUpdate :: FilePath -> Projection -> [Mapping] -> IO (Update,Permissions)
readUpdate dir entry rows = do
  let p = pId entry
      path = pPath entry
      expected = M.fromList [(cProjectionCommit c,cGitHash c) | c <- rows]
      origins = M.fromList [(cGitHash c,cOriginCommit c) | c <- rows]
  metadata <- absolute (dir </> ".git")
  present <- doesDirectoryExist metadata
  unless present (fail ("Missing exported Git repository at " ++ dir))
  mappings <- readMappings dir
  unless (mappings == expected) (fail ("Git projection mapping mismatch at " ++ dir))
  unmerged <- git dir ["ls-files","--unmerged","-z"]
  unless (B.null unmerged) (fail ("Resolve Git conflicts before sync in " ++ dir))
  (Source _ _ b refs revisions,edits) <- readSource dir p dir
  paths <- trackedPaths dir
  when (null path && manifestPath `elem` paths) (fail "The export manifest must remain untracked")
  permissions <- fmap M.fromList . fmap concat $ forM paths $ \file -> do
    full <- absolute (dir </> file)
    exists <- doesFileExist full
    if exists then do
      mode <- fileMode full
      pure [((p,file),mode)]
    else pure []
  current <- localRefs dir
  branchName <- line dir ["rev-parse","--abbrev-ref","HEAD"]
  unless (current == refs && b == branchName) (fail ("Git refs changed during sync in " ++ dir))
  pure (Update (Source p path b refs revisions) origins edits,permissions)

-- The whole copy is private until publishCopy has synced and renamed it.
-- Write the working snapshot, including pending additions and deletions.
writeCopy :: FilePath -> Repo -> Permissions -> IO ()
writeCopy out r permissions = do
  createDirectory out
  createDirectory (out </> ".nog")
  writeFile (out </> ".nog/lock") ""
  L.writeFile (out </> ".nog/state") (encodeRepo r)
  let snapshot = working r
      mounts = projectPaths snapshot
  forM_ mounts (createDirectoryIfMissing True . (out </>))
  forM_ (M.toList (files snapshot)) $ \(key@(p,file),bytes) -> do
    let path = out </> (mounts M.! p) </> file
    createDirectoryIfMissing True (takeDirectory path)
    B.writeFile path bytes
    setGitMode path (M.findWithDefault "100644" key permissions)

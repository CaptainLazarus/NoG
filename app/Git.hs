module Git (discoverGit, Conversion(..), convert) where

import Control.Monad (foldM, forM_, forM, unless, when, void)
import qualified Data.ByteString.Char8 as B
import qualified Data.Map.Strict as M
import Data.Maybe (fromMaybe)
import Data.IORef
import Data.Time (getCurrentTime)
import Data.Time.Clock.POSIX (utcTimeToPOSIXSeconds)
import NoG hiding (name)
import NoG.Git
import NoG.Recovery (requireComplete)
import NoG.Workspace (atomicWrite, inspectWorkspace, publishCopy)
import NoG.Storage (encodeRepo)
import Paths (absolute, fresh, owner, project, relative)
import System.Directory
import System.Exit (ExitCode(..))
import System.FilePath
import System.IO
import System.Process
import Text.Read (readMaybe)
import Git.Manifest (buildManifest, writeManifest)
import Git.Recovery (conversionFiles, addRecovery)
import Git.Metadata
import Git.Process (command, git, decode, encode, line)
import Git.Read (findRepos, localRefs, discoverGit, trackedPaths, treeEntries, readTree, readSource)
import Timing (timed)

data Conversion = Import | Export (Maybe FilePath) deriving Eq

data Options = Options
  { dryRun :: Bool, recursive :: Bool, output :: Maybe FilePath
  , separate :: Bool, depth :: Maybe Int, includeRoot :: Bool, includeAll :: Bool
  , withRecovery :: Bool }

parseOptions :: Conversion -> [String] -> IO Options
parseOptions conversion = parse (Options False False Nothing False Nothing False False False)
  where
    exporting = conversion /= Import
    parse opts [] = do
      case conversion of
        Export (Just _) | not (separate opts) -> fail "-p requires --separate for Git export"
        _ -> pure ()
      unless (separate opts) $ do
        when (withRecovery opts) (fail "--with-recovery requires --separate --root")
        when (includeAll opts) (fail "--all requires --separate")
        when (includeRoot opts) (fail "--root requires --separate")
        when (depth opts /= Nothing) (fail "--depth requires --separate")
      when (not (dryRun opts) && output opts == Nothing) (fail "Specify --output NEW_DIRECTORY or --dry-run")
      pure opts
    parse opts (arg:value:xs)
      | arg `elem` ["--output","-o"], output opts == Nothing = parse opts { output = Just value } xs
      | exporting, arg `elem` ["--depth","-D"], depth opts == Nothing =
          case readMaybe value of
            Just d | d >= 0 -> parse opts { depth = Just d } xs
            _ -> fail "--depth requires a non-negative integer"
    parse opts (arg:xs)
      | arg `elem` ["--dry-run","-n"], not (dryRun opts) = parse opts { dryRun = True } xs
      | not exporting, arg `elem` ["--recursive","-r"], not (recursive opts) = parse opts { recursive = True } xs
      | exporting, arg `elem` ["--separate","-s"], not (separate opts) = parse opts { separate = True } xs
      | exporting, arg `elem` ["--root","-R"], not (includeRoot opts) = parse opts { includeRoot = True } xs
      | exporting, arg `elem` ["--all","-a"], not (includeAll opts) = parse opts { includeAll = True } xs
      | exporting, arg == "--with-recovery", not (withRecovery opts) = parse opts { withRecovery = True } xs
      | otherwise = fail "Expected --dry-run or --output NEW_DIRECTORY"

convert :: Conversion -> FilePath -> [String] -> IO ()
convert conversion path args = do
  src <- absolute path
  opts <- parseOptions conversion args
  let dry = dryRun opts
  dest <- mapM absolute (output opts)
  forM_ dest $ \out -> do
    exists <- doesPathExist out
    when (exists || not (isAbsolute (makeRelative src out)) ||
          any (`elem` [".git",".nog"]) (splitDirectories out))
      (fail "Choose a new destination outside the source and metadata directories")
    ok <- doesDirectoryExist (takeDirectory out)
    unless ok (fail "Destination parent must exist")
  let finish action = case dest of
        Just out | not dry -> publishCopy out action >> putStrLn ("Created " ++ out)
        _ -> putStrLn "Dry run complete. No files written."
  case conversion of
    Import -> do
      dirs <- timed "discover" (findRepos (recursive opts) src)
      when (null dirs) (fail "No Git repositories found. Try --recursive on a parent directory.")
      out <- case dest of
        Just path' | not dry -> do
          prepareImportCopy src dirs path'
          putStrLn ("Copied tracked files to " ++ path' ++ ". Loading Git history...")
          pure path'
        _ -> pure ""
      ns <- fresh
      top <- fresh
      now <- getCurrentTime
      putStrLn "Loading Git history..."
      inputs <- timed "read Git histories" (mapM (readSource src top) dirs)
      let sources = map fst inputs
          edits = [(p,f,v) | (Source p _ _ _ _,changes) <- inputs, (f,v) <- changes]
          applyEdits initial = foldM (\acc (p,f,v) -> editFile p f v acc) initial edits
      r <- timed "assemble NoG history" (either fail pure (assemble ns top (takeFileName src) now sources))
      pending <- either fail pure (applyEdits r)
      putStrLn "History loaded. Assembling the NoG workspace..."
      putStrLn ("Importing history and tracked files from " ++ show (length dirs) ++ " Git repositories. Untracked and ignored files stay in the source.")
      if dry then putStrLn "Dry run complete. No files written."
      else do
        importCopy pending (zip dirs sources) out
        putStrLn "Verifying imported workspace files..."
        checked <- timed "verify imported workspace" (refreshImported out pending)
        putStrLn "Finalizing workspace metadata..."
        atomicWrite (out </> ".nog/state") (encodeRepo checked)
        removeFile (out </> ".nog-importing")
        putStrLn ("Created " ++ out)
    Export selector -> do
      r <- timed "inspect NoG workspace" (inspectWorkspace src >>= either fail pure)
      if separate opts
        then do
          anchor <- case selector of
            Just target -> relative src target >>= project r
            Nothing -> anchorProject src r <$> getCurrentDirectory
          exportSeparate src r anchor opts finish
        else do
          modes <- readExportModes src r
          timed "export Git repository" (exportGit modes r finish)

importCopy :: Repo -> [(FilePath,Source)] -> FilePath -> IO ()
importCopy r inputs out = do
  let workspaceMeta = out </> ".nog"
      meta = workspaceMeta </> "git"
      items = [(p,rev) | (_,Source p _ _ _ revs) <- inputs, rev <- revs]
      provenance = [(p,h) | (p,Revision h _ _ _ _ _ _) <- items]
      modes = [(workspace r,n,p,f,mode)
              | (n,(p,Revision _ _ _ _ _ _ revisionModes)) <- zip [1::Int ..] items
              , (f,mode) <- M.toList revisionModes]
  createDirectory workspaceMeta
  writeFile (workspaceMeta </> "lock") ""
  createDirectory meta
  writeFile (meta </> "commits") (unlines [show (n,p,h) | (n,(p,h)) <- zip [1::Int ..] provenance])
  writeFile (meta </> "modes") (unlines [show row | row <- modes])
  forM_ (zip [1 :: Int ..] inputs) $ \(repositoryNumber,(dir,Source p rel b heads _)) -> do
    putStrLn ("Saving Git bundle " ++ show repositoryNumber ++ "/" ++ show (length inputs) ++ " from " ++ dir ++ "...")
    let bundle = meta </> p <.> "bundle"
    void (git dir ["bundle","create",bundle,"HEAD","--branches","--tags"])
    saved <- git dir ["bundle","list-heads",bundle] >>= decode
    current <- localRefs dir
    let recordedRefs = lines saved
    unless (current == heads && lookup b heads == lookup "HEAD" [(key,val) | row <- recordedRefs, [val,key] <- [words row]] &&
            all (\(name,h) -> (h ++ " refs/heads/" ++ name) `elem` recordedRefs) heads)
      (fail "Git refs changed during conversion")
    currentTree <- treeEntries dir "HEAD"
    let mount = M.findWithDefault "" p (projectPaths (working r))
    forM_ currentTree $ \(mode,_,file) -> do
      exists <- doesFileExist (out </> mount </> file)
      when exists (setGitMode (out </> mount </> file) mode)
    writeFile (meta </> p <.> "source") (show (dir,rel,b,heads) ++ "\n")
    putStrLn ("Saved Git bundle from " ++ dir)

refreshImported :: FilePath -> Repo -> IO Repo
refreshImported out r = do
  let snapshot = working r
      paths = projectPaths snapshot
      readOne (p,f) _ = do
        let target = out </> (paths M.! p) </> f
        exists <- doesFileExist target
        if exists then Just <$> B.readFile target else pure Nothing
  current <- M.mapMaybe id <$> M.traverseWithKey readOne (files snapshot)
  pure r { working = snapshot { files = current } }

prepareImportCopy :: FilePath -> [FilePath] -> FilePath -> IO ()
prepareImportCopy src dirs out = do
  createDirectory out
  writeFile (out </> ".nog-importing")
    "NoG Git import is loading history. Editing ordinary files is safe; wait for completion before running nog commands there.\n"
  forM_ dirs $ \dir -> do
    paths <- trackedPaths dir
    let mount = if dir == src then "" else makeRelative src dir
    forM_ paths $ \file -> do
      let source = dir </> file
          target = out </> mount </> file
      exists <- doesFileExist source
      when exists $ do
        createDirectoryIfMissing True (takeDirectory target)
        copyFile source target
        permissions <- getPermissions source
        setPermissions target permissions

exportGit :: ExportModes -> Repo -> ((FilePath -> IO ()) -> IO ()) -> IO ()
exportGit modes r finish = do
  unless (working r == tree (base r) && not (detached r))
    (fail "Select a branch and commit pending changes before export")
  let b = active r (root r)
      refs = [(name',f) | ((p,name'),f) <- M.toList (branches r), p == root r]
  unless (M.member (root r,b) (branches r)) (fail "Active root branch is missing")
  let order = ordered r
      marks = M.fromList (zip order [1::Int ..])
      mark k = ":" ++ show (marks M.! k)
      ref k = "refs/nog/commits/" ++ show (marks M.! k)
      matching f = [k | k <- M.elems (tips f), recorded (graph r M.! k) == f]
  heads <- forM refs $ \(branchName,f) -> do
    void (git "/" ["check-ref-format","refs/heads/" ++ branchName])
    let target = if branchName == b then base r else f
    pure (branchName,target,matching target)
  let mixed = [(name,f) | (name,f,[]) <- heads]
      mixedMarks = M.fromList (zip (map fst mixed) [length order + 1 ..])
      mixedMark name = ":" ++ show (mixedMarks M.! name)
      headMark (_,_,k:_) = mark k
      headMark (name,_,[]) = mixedMark name
      headFrame (_,_, k:_) = recorded (graph r M.! k)
      headFrame (_,f,[]) = f
  putStrLn ("Exporting " ++ show (length order + length mixed) ++ " commits and root branches " ++ unwords (map (\(name,_,_) -> name) heads))
  finish $ \out -> do
    createDirectory out
    void (git out ["init","--quiet","--template=","--initial-branch=" ++ b])
    cmd <- command out ["fast-import","--quiet","--date-format=raw-permissive"]
    withCreateProcess cmd { std_in = CreatePipe, std_out = NoStream } $ \input _ _ ph -> do
      h <- maybe (fail "Missing Git input pipe") pure input
      let send = B.hPutStrLn h . encode
          block bytes = send ("data " ++ show (B.length bytes)) >> B.hPutStrLn h bytes
          sendTree frame = do
            send "deleteall"
            let permissions = frameModes modes r frame
            forM_ (M.toList (filesystem (tree frame))) $ \(file,contents) -> do
              send ("M " ++ permissions M.! file ++ " inline \"" ++ concatMap escape file ++ "\"")
              block contents
            send ""
      forM_ order $ \k -> do
        let c = graph r M.! k
            who = author c
            identity = if '>' `elem` who then who else who ++ " <nog@localhost>"
        when (any (`elem` "\r\n\0") identity) (fail "Invalid Git author")
        send ("commit " ++ ref k)
        send ("mark " ++ mark k)
        send ("committer " ++ identity ++ " " ++ show (floor (utcTimeToPOSIXSeconds (timestamp c)) :: Integer) ++ " +0000")
        block (encode (message c))
        forM_ (zip ("from ":repeat "merge ") (parents r k)) $ \(prefix,parentId) -> send (prefix ++ mark parentId)
        sendTree (recorded c)
      forM_ mixed $ \(name',frame) -> do
        let parentIds = unique (M.elems (tips frame))
            parentHashes = map mark parentIds
        send ("commit refs/nog/branches/" ++ name')
        send ("mark " ++ mixedMark name')
        send "committer NoG <nog@localhost> 0 +0000"
        block (encode ("Mixed branch " ++ name'))
        case parentHashes of
          [] -> pure ()
          (first:rest) -> do
            send ("from " ++ first)
            forM_ rest (send . ("merge " ++))
        sendTree frame
      forM_ heads $ \headSpec@(name',_,_) -> do
        send ("reset refs/heads/" ++ name')
        send ("from " ++ headMark headSpec)
        send ""
      send "done"
      hClose h
      code <- waitForProcess ph
      unless (code == ExitSuccess) (fail "Git import stream rejected")
    hashes <- M.fromList <$> mapM (\k -> (,) k <$> line out ["rev-parse",ref k]) order
    cache <- newIORef M.empty
    let verifyTree oid frame = do
          (paths,permissions) <- readTree cache out oid
          unless (paths == filesystem (tree frame) && permissions == frameModes modes r frame)
            (fail ("Export tree verification failed for " ++ oid))
    forM_ order $ \k -> do
      let oid = hashes M.! k
      verifyTree oid (recorded (graph r M.! k))
      ps <- words <$> line out ["show","-s","--format=%P",oid]
      unless (ps == map (hashes M.!) (parents r k))
        (fail ("Export verification failed for " ++ show k))
    forM_ heads $ \headSpec@(name,_,_) -> do
      oid <- line out ["rev-parse","refs/heads/" ++ name]
      verifyTree oid (headFrame headSpec)
    void (git out ["read-tree","--reset","-u","HEAD"])
    forM_ (M.toList (filesystem (working r))) $ \(path,bytes) -> do
      value <- B.readFile (out </> path)
      unless (value == bytes) (fail ("Git checkout changed bytes at " ++ path))
    void (git out ["fsck","--full","--no-dangling"])
    writeFile (out </> ".git/nog-commits") (unlines (map show (M.toList hashes)))
  where
    unique [] = []
    unique (x:xs) = x : unique (filter (/= x) xs)
    escape '\n' = "\\n"
    escape '\r' = "\\r"
    escape '\t' = "\\t"
    escape '"' = "\\\""
    escape '\\' = "\\\\"
    escape c = [c]

-- Export each selected project as its own Git repository. The projections
-- retain NoG project IDs and origin IDs; only the Git object IDs are new.
exportSeparate :: FilePath -> Repo -> ProjectId -> Options
               -> ((FilePath -> IO ()) -> IO ()) -> IO ()
exportSeparate src source anchor opts finish = do
  unless (working source == tree (base source) && not (detached source))
    (fail "Select a branch and commit pending changes before export")
  let levels = fromMaybe 1 (depth opts)
      limit = if includeAll opts then Nothing else Just levels
  (selected,omitted) <- either fail pure (separateScope anchor limit (includeRoot opts) source)
  archiveFiles <- if withRecovery opts then do
    either fail pure (requireComplete source anchor (map fst selected))
    Just <$> conversionFiles src
    else pure Nothing
  unless (null omitted) $ do
    putStrLn ("Omitted descendants beyond depth " ++ show levels ++ " (use --all to include them):")
    mapM_ (putStrLn . ("  " ++)) omitted
  modes <- readExportModes src source
  projections <- forM selected $ \(p,mount) -> do
    ns <- fresh
    projected <- either fail pure (extractProject ns p source)
    pure (p,mount,projected)
  putStrLn ("Exporting " ++ show (length projections) ++ " separate Git repositories from " ++ anchor)
  when (withRecovery opts) (putStrLn "Including full NoG history and Git conversion metadata for recovery.")
  finish $ \out -> do
    unless (includeRoot opts) (createDirectory out)
    forM_ projections $ \(_,mount,projected) -> do
      let target = out </> mount
      unless (null mount) (createDirectoryIfMissing True (takeDirectory target))
      timed ("export Git project " ++ root projected) (exportGit modes projected (\write -> write target))
    -- Keep the generated manifest out of an ordinary git add at the root.
    when (includeRoot opts) $ do
      createDirectoryIfMissing True (out </> ".git/info")
      appendFile (out </> ".git/info/exclude") ("/" ++ manifestPath ++ "\n")
    manifest <- buildManifest out source anchor levels (includeRoot opts) (includeAll opts) projections
    case archiveFiles of
      Nothing -> writeManifest out manifest
      Just paths -> addRecovery out source modes paths manifest >>= writeManifest out

anchorProject :: FilePath -> Repo -> FilePath -> ProjectId
anchorProject src r current =
  let rel = makeRelative src current
  in if isAbsolute rel || any (== "..") (splitDirectories rel)
       then root r
       else fst (owner r (if rel == "." then "" else rel))

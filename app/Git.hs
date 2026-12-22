module Git (discoverGit, convert) where

import Control.Monad (foldM, forM_, forM, unless, when, void)
import qualified Data.ByteString.Char8 as B
import qualified Data.Map.Strict as M
import Data.List (intercalate)
import Data.Maybe (fromMaybe)
import Data.IORef
import Data.Time (getCurrentTime)
import Data.Time.Clock.POSIX (utcTimeToPOSIXSeconds)
import NoG hiding (name)
import NoG.Git
import NoG.Workspace (atomicWrite, inspectWorkspace, publishCopy)
import NoG.Storage (encodeRepo)
import Paths (absolute, fresh, owner)
import System.Directory
import System.Exit (ExitCode(..))
import System.FilePath
import System.IO
import System.Process
import Text.Read (readMaybe)
import Git.Metadata
import Git.Process (command, git, decode, encode, line)
import Git.Read (findRepos, localRefs, discoverGit, trackedPaths, treeEntries, readTree, readSource)
import Timing (timed)

convert :: Bool -> FilePath -> [String] -> IO ()
convert importing path args = do
  src <- absolute path
  let parse dry recursive output separate depth includeRoot includeAll [] =
        pure (dry,recursive,output,separate,depth,includeRoot,includeAll)
      parse False rec out sep dep root' all' (arg:xs)
        | arg `elem` ["--dry-run", "-n"] = parse True rec out sep dep root' all' xs
      parse dry False out sep dep root' all' (arg:xs)
        | importing && arg `elem` ["--recursive", "-r"] = parse dry True out sep dep root' all' xs
      parse dry rec Nothing sep dep root' all' (arg:out:xs)
        | arg `elem` ["--output", "-o"] = parse dry rec (Just out) sep dep root' all' xs
      parse dry rec out False dep root' all' (arg:xs)
        | not importing && arg `elem` ["--separate", "-s"] = parse dry rec out True dep root' all' xs
      parse dry rec out sep Nothing root' all' (arg:n:xs)
        | not importing && arg `elem` ["--depth", "-D"] =
        case readMaybe n of
          Just d | d >= 0 -> parse dry rec out sep (Just d) root' all' xs
          _ -> fail "--depth requires a non-negative integer"
      parse dry rec out sep dep False all' (arg:xs)
        | not importing && arg `elem` ["--root", "-R"] = parse dry rec out sep dep True all' xs
      parse dry rec out sep dep root' False (arg:xs)
        | not importing && arg `elem` ["--all", "-a"] = parse dry rec out sep dep root' True xs
      parse _ _ _ _ _ _ _ _ = fail "Expected --dry-run or --output NEW_DIRECTORY"
  (dry,recursive,output,separate,depth,includeRoot,includeAll) <- parse False False Nothing False Nothing False False args
  when (separate && importing) (fail "--separate is only supported for Git export")
  when (includeAll && not separate) (fail "--all requires --separate")
  when (includeRoot && not separate) (fail "--root requires --separate")
  when (depth /= Nothing && not separate) (fail "--depth requires --separate")
  when (not dry && output == Nothing) (fail "Specify --output NEW_DIRECTORY or --dry-run")
  dest <- mapM absolute output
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
  if importing then do
    dirs <- timed "discover" (findRepos recursive src)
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
  else do
    r <- timed "inspect NoG workspace" (inspectWorkspace src >>= either fail pure)
    if separate
      then exportSeparate src r (fromMaybe 1 depth) includeRoot includeAll finish
      else exportGit src r finish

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
        if exists then Just . B.unpack <$> B.readFile target else pure Nothing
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

exportGit :: FilePath -> Repo -> ((FilePath -> IO ()) -> IO ()) -> IO ()
exportGit src r finish = timed "export Git repository" (exportGitWithModes src r r finish)

-- Export a project projection while resolving executable bits against the
-- original mounted workspace paths.
exportGitProjection :: FilePath -> Repo -> Repo -> ((FilePath -> IO ()) -> IO ()) -> IO ()
exportGitProjection src source projected finish =
  timed ("export Git project " ++ root projected) (exportGitWithModes src projected source finish)

exportGitWithModes :: FilePath -> Repo -> Repo -> ((FilePath -> IO ()) -> IO ()) -> IO ()
exportGitWithModes src r modeSource finish = do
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
  modes <- readModeTable src
  currentModes <- if modeSource == r
                    then currentFileModes src r
                    else currentFileModesFrom src modeSource r
  putStrLn ("Exporting " ++ show (length order + length mixed) ++ " commits and root branches " ++ unwords (map (\(name,_,_) -> name) heads))
  finish $ \out -> do
    createDirectory out
    void (git out ["init","--quiet","--template=","--initial-branch=" ++ b])
    cmd <- command out ["fast-import","--quiet","--date-format=raw-permissive"]
    withCreateProcess cmd { std_in = CreatePipe, std_out = NoStream } $ \input _ _ ph -> do
      h <- maybe (fail "Missing Git input pipe") pure input
      let send = B.hPutStrLn h . encode
          block bytes = send ("data " ++ show (B.length bytes)) >> B.hPutStrLn h bytes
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
        send "deleteall"
        forM_ (M.toList (filesystem (tree (recorded c)))) $ \(file,contents) -> do
          let mode = case logicalPath (tree (recorded c)) file of
                Just (p,f) -> M.findWithDefault (M.findWithDefault "100644" file currentModes) (fst k,snd k,p,f) modes
                Nothing -> M.findWithDefault "100644" file currentModes
          send ("M " ++ mode ++ " inline \"" ++ concatMap escape file ++ "\"")
          block (B.pack contents)
        send ""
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
        send "deleteall"
        forM_ (M.toList (filesystem (tree frame))) $ \(file,contents) -> do
          let mode = case logicalPath (tree frame) file of
                Just (p,f) -> case M.lookup p (tips frame) of
                  Just parentId -> M.findWithDefault (M.findWithDefault "100644" file currentModes) (fst parentId,snd parentId,p,f) modes
                  Nothing -> M.findWithDefault "100644" file currentModes
                Nothing -> M.findWithDefault "100644" file currentModes
          send ("M " ++ mode ++ " inline \"" ++ concatMap escape file ++ "\"")
          block (B.pack contents)
        send ""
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
    forM_ order $ \k -> do
      let oid = hashes M.! k
      (paths,_) <- readTree cache out oid
      ps <- words <$> line out ["show","-s","--format=%P",oid]
      unless (paths == filesystem (tree (recorded (graph r M.! k))) && ps == map (hashes M.!) (parents r k))
        (fail ("Export verification failed for " ++ show k))
    forM_ heads $ \headSpec@(name,_,_) -> do
      oid <- line out ["rev-parse","refs/heads/" ++ name]
      (paths,_) <- readTree cache out oid
      unless (paths == filesystem (tree (headFrame headSpec))) (fail ("Branch export verification failed for " ++ name))
    void (git out ["read-tree","--reset","-u","HEAD"])
    forM_ (M.toList (filesystem (working r))) $ \(path,bytes) -> do
      value <- B.readFile (out </> path)
      unless (value == B.pack bytes) (fail ("Git checkout changed bytes at " ++ path))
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
exportSeparate :: FilePath -> Repo -> Int -> Bool -> Bool
               -> ((FilePath -> IO ()) -> IO ()) -> IO ()
exportSeparate src source depth includeRoot includeAll finish = do
  unless (working source == tree (base source) && not (detached source))
    (fail "Select a branch and commit pending changes before export")
  cwd <- getCurrentDirectory
  let anchor = anchorProject src cwd source
      distances = descendantDistances source anchor
      selected = [p | (p,n) <- M.toList distances
                    , (p == anchor && includeRoot) || (p /= anchor && (includeAll || n <= depth))]
  when (null selected) (fail "No projects selected for separate export")
  projections <- forM selected $ \p -> do
    ns <- fresh
    projected <- either fail pure (extractProject ns p source)
    let mount = projectPaths (working source) M.! p
        anchorMount = projectPaths (working source) M.! anchor
        relativeMount = if null anchorMount then mount else makeRelative anchorMount mount
        output = if p == anchor then "" else relativeMount
    pure (p,output,projected)
  putStrLn ("Exporting " ++ show (length projections) ++ " separate Git repositories from " ++ anchor)
  finish $ \out -> do
    let hasRoot = any (null . snd3) projections
    unless hasRoot (createDirectory out)
    forM_ (filter (null . snd3) projections ++ filter (not . null . snd3) projections) $ \(_,relativeMount,projected) -> do
      let target = if null relativeMount then out else out </> relativeMount
      unless (null relativeMount) (createDirectoryIfMissing True (takeDirectory target))
      exportGitProjection src source projected (\write -> write target)
    writeFile (out </> "nog-export.json") (manifest source anchor depth includeRoot includeAll projections)
  where
    snd3 (_,x,_) = x

anchorProject :: FilePath -> FilePath -> Repo -> ProjectId
anchorProject src cwd r =
  let rel = makeRelative src cwd
  in if isAbsolute rel || rel == ".." || any (== "..") (splitDirectories rel)
       then root r
       else fst (owner r (if rel == "." then "" else rel))

descendantDistances :: Repo -> ProjectId -> M.Map ProjectId Int
descendantDistances r anchor =
  let ps = projects (working r)
      children = M.fromListWith (++) [(q,[p]) | (p,pr) <- M.toList ps, Just q <- [parent pr]]
      visit seen [] = seen
      visit seen ((p,n):rest)
        | M.member p seen = visit seen rest
        | otherwise = visit (M.insert p n seen)
            (rest ++ [(q,n + 1) | q <- M.findWithDefault [] p children])
  in visit M.empty [(anchor,0)]

manifest :: Repo -> ProjectId -> Int -> Bool -> Bool
         -> [(ProjectId,FilePath,Repo)] -> String
manifest source anchor depth includeRoot includeAll entries =
  unlines
    [ "{"
    , "  \"format\": \"nog-separate-git-v1\","
    , "  \"workspace_id\": " ++ jsonString (workspace source) ++ ","
    , "  \"anchor_project\": " ++ jsonString anchor ++ ","
    , "  \"depth\": " ++ show depth ++ ","
    , "  \"include_root\": " ++ jsonBool includeRoot ++ ","
    , "  \"include_all\": " ++ jsonBool includeAll ++ ","
    , "  \"projects\": ["
    , intercalate ",\n" (map projectEntry entries)
    , "  ],"
    , "  \"commits\": ["
    , intercalate ",\n" (map commitEntry (concatMap (M.toList . graph . thd3) entries))
    , "  ]"
    , "}"
    ]
  where
    projectEntry (p,path,r) = "    {\"id\": " ++ jsonString p
      ++ ", \"path\": " ++ jsonString path
      ++ ", \"parent_id\": " ++ maybe "null" jsonString (parent =<< M.lookup p (projects (working source)))
      ++ ", \"branch\": " ++ jsonString (active r (root r))
      ++ ", \"projection_workspace_id\": " ++ jsonString (workspace r) ++ "}"
    commitEntry (k,c) = "    {\"projection_commit\": " ++ jsonId k
      ++ ", \"origin_commit\": " ++ jsonId (origin c) ++ "}"
    thd3 (_,_,x) = x

jsonBool :: Bool -> String
jsonBool True = "true"
jsonBool False = "false"

jsonId :: CommitId -> String
jsonId (ns,n) = "[" ++ jsonString ns ++ ", " ++ show n ++ "]"

jsonString :: String -> String
jsonString value = '"' : concatMap escapeJson value ++ "\""
  where
    escapeJson '"' = "\\\""
    escapeJson '\\' = "\\\\"
    escapeJson '\n' = "\\n"
    escapeJson '\r' = "\\r"
    escapeJson '\t' = "\\t"
    escapeJson c = [c]

module Git (discoverGit, convert) where

import Control.Monad (foldM, forM_, forM, unless, when, void)
import qualified Data.ByteString.Char8 as B
import qualified Data.Map.Strict as M
import Data.IORef
import Data.Time (getCurrentTime)
import Data.Time.Clock.POSIX (utcTimeToPOSIXSeconds)
import NoG hiding (name)
import NoG.Git
import NoG.Workspace
import Paths (absolute, fresh)
import System.Directory
import System.Exit (ExitCode(..))
import System.FilePath
import System.IO
import System.Process
import Git.Metadata
import Git.Process (command, git, decode, encode, line)
import Git.Read (findRepos, localRefs, discoverGit, treeEntries, readTree, readSource)

convert :: Bool -> FilePath -> [String] -> IO ()
convert importing path args = do
  src <- absolute path
  let parse dry recursive output [] = pure (dry,recursive,output)
      parse False rec out ("--dry-run":xs) = parse True rec out xs
      parse dry False out ("--recursive":xs) | importing = parse dry True out xs
      parse dry rec Nothing ("--output":out:xs) = parse dry rec (Just out) xs
      parse _ _ _ _ = fail "Expected --dry-run or --output NEW_DIRECTORY"
  (dry,recursive,output) <- parse False False Nothing args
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
    dirs <- findRepos recursive src
    when (null dirs) (fail "No Git repositories found. Try --recursive on a parent directory.")
    ns <- fresh
    top <- fresh
    now <- getCurrentTime
    inputs <- mapM (readSource src top) dirs
    let sources = map fst inputs
        edits = [(p,f,v) | (Source p _ _ _ _,changes) <- inputs, (f,v) <- changes]
        applyEdits initial = foldM (\acc (p,f,v) -> editFile p f v acc) initial edits
    r <- either fail pure (assemble ns top (takeFileName src) now sources)
    pending <- either fail pure (applyEdits r)
    putStrLn ("Importing history and tracked files from " ++ show (length dirs) ++ " Git repositories. Untracked and ignored files stay in the source.")
    finish $ \out -> do
      importCopy r (zip dirs sources) out
      unless (null edits) (void (updateWorkspace out applyEdits >>= either fail pure))
      checked <- inspectWorkspace out >>= either fail pure
      unless (checked == pending) (fail "Imported state or files failed verification")
  else do
    r <- inspectWorkspace src >>= either fail pure
    exportGit src r finish

importCopy :: Repo -> [(FilePath,Source)] -> FilePath -> IO ()
importCopy r inputs out = do
  _ <- exportWorkspace out r >>= either fail pure
  let meta = out </> ".nog/git"
      items = [(p,rev) | (_,Source p _ _ _ revs) <- inputs, rev <- revs]
      provenance = [(p,h) | (p,Revision h _ _ _ _ _ _) <- items]
      modes = [(workspace r,n,p,f,mode)
              | (n,(p,Revision _ _ _ _ _ _ revisionModes)) <- zip [1::Int ..] items
              , (f,mode) <- M.toList revisionModes]
  createDirectory meta
  writeFile (meta </> "commits") (unlines [show (n,p,h) | (n,(p,h)) <- zip [1::Int ..] provenance])
  writeFile (meta </> "modes") (unlines [show row | row <- modes])
  forM_ inputs $ \(dir,Source p rel b heads _) -> do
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
    forM_ currentTree $ \(mode,_,file) -> setGitMode (out </> mount </> file) mode
    writeFile (meta </> p <.> "source") (show (dir,rel,b,heads) ++ "\n")

exportGit :: FilePath -> Repo -> ((FilePath -> IO ()) -> IO ()) -> IO ()
exportGit src r finish = do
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
  currentModes <- currentFileModes src r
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

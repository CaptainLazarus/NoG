module Git.Metadata
  ( ExportModes(..), parseModeTable, setGitMode, fileMode, readExportModes, frameModes ) where

import qualified Data.Map.Strict as M
import NoG
import NoG.Recovery (Permissions)
import qualified System.Posix.Files as P
import System.FilePath
import System.IO.Error (catchIOError, isDoesNotExistError)
import Text.Read (readMaybe)

setGitMode :: FilePath -> String -> IO ()
setGitMode path mode = case mode of
  "100644" -> P.setFileMode path 0o644
  "100755" -> P.setFileMode path 0o755
  _ -> fail ("Unsupported Git mode " ++ mode ++ " at " ++ path)

type ModeTable = M.Map (String,Int,ProjectId,FilePath) String

readModeTable :: FilePath -> IO ModeTable
readModeTable dir = catchIOError (do
  contents <- readFile (dir </> ".nog/git/modes")
  parseModeTable contents) $ \e ->
  if isDoesNotExistError e then pure M.empty else ioError e

parseModeTable :: String -> IO ModeTable
parseModeTable contents = M.fromList <$> mapM parse (lines contents)
  where
    parse row = case readMaybe row of
      Just (ns,n,p,f,mode) | mode `elem` ["100644","100755"] -> pure ((ns,n,p,f),mode)
      _ -> fail "Invalid Git mode metadata"

-- Keep current permissions keyed by project-local path. A projection can
-- remount the project at the root and renumber every commit.
data ExportModes = ExportModes ModeTable Permissions

readExportModes :: FilePath -> Repo -> IO ExportModes
readExportModes dir source = do
  historyModes <- readModeTable dir
  let snapshot = working source
      paths = projectPaths snapshot
      current (p,file) _ = fileMode (dir </> (paths M.! p) </> file)
  ExportModes historyModes <$> M.traverseWithKey current (files snapshot)

fileMode :: FilePath -> IO String
fileMode path = do
  st <- P.getSymbolicLinkStatus path
  pure (if P.fileMode st `P.intersectFileModes` 0o111 /= 0 then "100755" else "100644")

-- Each project in a mixed frame has its own tip. The origin of that tip
-- uses the IDs recorded by import, even in a separate Git repository.
frameModes :: ExportModes -> Repo -> Frame -> M.Map FilePath String
frameModes (ExportModes historical current) r frame =
  M.fromList [(paths M.! p </> file, mode p file) | (p,file) <- M.keys (files snapshot)]
  where
    snapshot = tree frame
    paths = projectPaths snapshot
    origins = M.map (origin . (graph r M.!)) (tips frame)
    mode p file = case M.lookup p origins of
      Just (ns,n) -> M.findWithDefault fallback (ns,n,p,file) historical
      Nothing -> fallback
      where fallback = M.findWithDefault "100644" (p,file) current

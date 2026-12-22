module Git.Metadata
  ( ModeTable, setGitMode, readModeTable, currentFileModes, logicalPath ) where

import Data.List (isPrefixOf)
import Data.Maybe (listToMaybe)
import qualified Data.Map.Strict as M
import NoG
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
  rows <- lines <$> readFile (dir </> ".nog/git/modes")
  pairs <- mapM parse rows
  pure (M.fromList pairs)) $ \e ->
  if isDoesNotExistError e then pure M.empty else ioError e
  where
    parse row = case readMaybe row of
      Just (ns,n,p,f,mode) -> pure ((ns,n,p,f),mode)
      Nothing -> fail "Invalid Git mode metadata"

currentFileModes :: FilePath -> Repo -> IO (M.Map FilePath String)
currentFileModes dir r = fmap M.fromList $ mapM mode (M.keys (filesystem (working r)))
  where
    mode file = do
      st <- P.getSymbolicLinkStatus (dir </> file)
      let execute = P.fileMode st `P.intersectFileModes` 0o111 /= 0
      pure (file, if execute then "100755" else "100644")

logicalPath :: Snapshot -> FilePath -> Maybe (ProjectId,FilePath)
logicalPath snap file = listToMaybe
  [ (p,makeRelative mount file)
  | (p,mount) <- M.toList (projectPaths snap)
  , let rel = makeRelative mount file
  , not (isAbsolute rel)
  , rel /= ".."
  , not (".." `isPrefixOf` rel)
  ]

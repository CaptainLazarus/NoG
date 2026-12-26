module Paths (absolute, discover, relative, owner, project, scan, nestedNotice, fresh) where

import Control.Monad (foldM, when)
import qualified Data.ByteString as B
import Data.List (inits, isPrefixOf, maximumBy, sort)
import qualified Data.Map.Strict as M
import Data.Ord (comparing)
import NoG
import Ignore (ignored, loadRules)
import Numeric (showHex)
import System.Directory
import System.FilePath
import System.IO.Error (catchIOError, isDoesNotExistError)
import System.IO (hPutStrLn, stderr, withBinaryFile, IOMode(ReadMode))

fresh :: IO String
fresh = do
  bytes <- withBinaryFile "/dev/urandom" ReadMode (flip B.hGet 16)
  when (B.length bytes /= 16) (fail "Cannot generate identifier")
  pure (concatMap (\b -> tail (showHex (256 + fromIntegral b :: Int) "")) (B.unpack bytes))

-- Keep the final path lexical so symlinks cannot silently select other files.
absolute :: FilePath -> IO FilePath
absolute input = do
  when (null input) (fail "Empty path")
  path <- makeAbsolute input
  let step dir ".." = pure (takeDirectory dir)
      step dir component = do
        let next = dir </> component
        link <- catchIOError (pathIsSymbolicLink next) $ \e ->
          if isDoesNotExistError e then pure False else ioError e
        when link (fail ("Symlink in path: " ++ next))
        pure next
  foldM step "/" (drop 1 (splitDirectories path))

discover :: FilePath -> IO (Maybe FilePath)
discover dir = do
  found <- doesPathExist (dir </> ".nog")
  if found then pure (Just dir)
  else if takeDirectory dir == dir then pure Nothing else discover (takeDirectory dir)

relative :: FilePath -> FilePath -> IO FilePath
relative dir path = do
  full <- absolute path
  let rel = makeRelative dir full
  when (isAbsolute rel || any (`elem` [".git",".nog",".."]) (splitDirectories rel))
    (fail ("Outside usable workspace paths: " ++ path))
  pure (if rel == "." then "" else rel)

owner :: Repo -> FilePath -> (ProjectId,FilePath)
owner r path = (p, joinPath (drop (length mount) parts))
  where
    parts = splitDirectories path
    candidates = [(q,components) | (q,f) <- M.toList (projectPaths (working r)),
                  let components = splitDirectories f, components `isPrefixOf` parts]
    (p,mount) = maximumBy (comparing (length . snd)) candidates

project :: Repo -> FilePath -> IO ProjectId
project r path = case owner r path of
  (p,"") -> pure p
  _ -> fail ("No project mounted at " ++ path)

nestedNotice :: FilePath -> String
nestedNotice path = "Skipping nested NoG workspace at " ++ path ++
  ". To include it, move it outside the parent and run nog attach SOURCE."

-- Check each ancestor even for direct arguments such as nested/src/file.
-- Never load ignore files from across a repository boundary.
scan :: Bool -> FilePath -> FilePath -> IO [FilePath]
scan notices dir rel = descend [] (map joinPath (init (inits (splitDirectories rel))))
  where
    descend rules [] = visit rules rel
    descend rules (path:rest) = inside path $ do
      local <- loadRules (dir </> path) path
      descend (rules ++ local) rest

    inside "" action = action
    inside path action = do
      let full = dir </> path
      nog <- doesPathExist (full </> ".nog")
      git <- doesPathExist (full </> ".git")
      when (nog && notices) (hPutStrLn stderr (nestedNotice path))
      if nog || git then pure [] else action

    visit rules path = do
      let full = dir </> path
      link <- pathIsSymbolicLink full
      if link then pure [] else do
        directory <- doesDirectoryExist full
        if ignored rules path directory && (not directory || path /= rel) then pure []
        else if not directory then pure [path]
        else inside path $ do
          local <- loadRules full path
          entries <- sort <$> listDirectory full
          let children = [path </> item | item <- entries, item /= ".nog", item /= ".git"]
          concat <$> mapM (visit (rules ++ local)) children

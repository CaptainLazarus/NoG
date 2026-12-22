module Paths (absolute, discover, relative, owner, project, scan, fresh) where

import Control.Monad (foldM, forM, when)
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
import System.IO (withBinaryFile, IOMode(ReadMode))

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

-- Directory arguments recurse through ordinary directories only.
scan :: FilePath -> FilePath -> IO [FilePath]
scan dir rel = do
  inherited <- ancestorRules rel
  scanWith inherited rel
  where
    ancestorRules path = foldM add [] (map joinPath (init (inits (splitDirectories path))))
      where
        add rules rulePath = (rules ++) <$> loadRules (dir </> rulePath) rulePath

    scanWith inherited path = do
      let full = dir </> path
      link <- pathIsSymbolicLink full
      if link then pure [] else do
        directory <- doesDirectoryExist full
        if not directory then pure [path | not (ignored inherited path False)] else do
          local <- loadRules full path
          let rules = inherited ++ local
          scanDirectory rules full path

    scanDirectory rules full path = do
      link <- pathIsSymbolicLink full
      if link then pure [] else do
        directory <- doesDirectoryExist full
        if not directory then pure [path] else do
          nested <- or <$> mapM (doesPathExist . (full </>)) [".nog",".git"]
          if nested && not (null path) then pure [] else do
            entries <- sort <$> listDirectory full
            concat <$> forM entries (visit rules path full)

    visit rules parentPath full item = do
      let path = if null parentPath then item else parentPath </> item
          entry = full </> item
      if item `elem` [".nog", ".git"] then pure [] else do
        directory <- doesDirectoryExist entry
        if ignored rules path directory then pure []
        else if directory then scanWith rules path else scanDirectory rules entry path

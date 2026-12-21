module NoG.FileSystem
  ( validPath, validateFiles, local, materialize ) where

import Data.List (isPrefixOf, sort)
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as M
import NoG.Types (FileSystem, ProjectId, Result, require)
import System.FilePath ((</>), splitDirectories, isRelative, joinPath)

validPath :: FilePath -> Bool
validPath path = isRelative path && not (null path) && joinPath parts == path
  && all (\x -> x /= "." && x /= ".." && '/' `notElem` x && '\0' `notElem` x) parts
  where parts = splitDirectories path

-- A mount occupies the same namespace as a file in its owner.
validateFiles :: [(ProjectId,FilePath)] -> FileSystem -> Result ()
validateFiles mounts contents = do
  require (all (validPath . snd) (M.keys contents)) "Invalid file"
  let ordered = sort [q : splitDirectories f | (q,f) <- M.keys contents ++ mounts]
  require (and [not (a `isPrefixOf` b) | (a,b) <- zip ordered (drop 1 ordered)])
          "File or project path collision"

-- Keys are sorted by owner first. Only visit the requested owner's range.
local :: FileSystem -> ProjectId -> Map FilePath String
local contents p = M.mapKeysMonotonic snd
  (M.takeWhileAntitone ((== p) . fst) (M.dropWhileAntitone ((< p) . fst) contents))

materialize :: Map ProjectId FilePath -> FileSystem -> Map FilePath String
materialize paths contents =
  M.fromList [(paths M.! p </> f,v) | ((p,f),v) <- M.toList contents]

module NoG.Path (validPath, reserved) where

import System.FilePath (splitDirectories, isRelative, joinPath)

validPath :: FilePath -> Bool
validPath path = isRelative path && not (null path) && joinPath parts == path
  && all (\x -> x /= "." && x /= ".." && '/' `notElem` x && '\0' `notElem` x) parts
  where parts = splitDirectories path

reserved :: FilePath -> Bool
reserved = any (`elem` [".git",".nog"]) . splitDirectories

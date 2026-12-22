module Ignore (loadRules, ignored) where

import Control.Monad (forM)
import Data.List (tails)
import System.FilePath (makeRelative, splitDirectories, (</>))
import System.IO.Error (catchIOError, isDoesNotExistError)

data Rule = Rule
  { ruleBase :: FilePath
  , ruleSegments :: [String]
  , ruleAnchor :: Bool
  , ruleDirectoryOnly :: Bool
  , ruleNegated :: Bool
  }

-- Read the Git-compatible ignore files that apply to one directory.  The
-- NoG file comes last so a project can override an inherited Git rule.
loadRules :: FilePath -> FilePath -> IO [Rule]
loadRules full rel = concat <$> forM [".gitignore", ".nogignore"] (readRules full rel)
  where
    readRules dir base name = do
      content <- catchIOError (readFile (dir </> name)) $ \e ->
        if isDoesNotExistError e then pure "" else ioError e
      pure [rule | line <- lines content, Just rule <- [parseRule base line]]

parseRule :: FilePath -> String -> Maybe Rule
parseRule base raw = do
  let line = trimCR raw
  if null line || head line == '#' then Nothing else do
    let (negated, body0) = case line of
          ('!':rest) -> (True, rest)
          _ -> (False, line)
        directoryOnly = not (null body0) && last body0 == '/'
        body1 = if directoryOnly then init body0 else body0
        anchor = not (null body1) && head body1 == '/'
        body = if anchor then tail body1 else body1
        segments = splitDirectories body
    if null body || null segments then Nothing
    else Just (Rule base segments anchor directoryOnly negated)
  where
    trimCR xs = if not (null xs) && last xs == '\r' then init xs else xs

ignored :: [Rule] -> FilePath -> Bool -> Bool
ignored rules path isDirectory = foldl apply False rules
  where
    apply state rule
      | ruleDirectoryOnly rule && not isDirectory = state
      | matches rule path = not (ruleNegated rule)
      | otherwise = state

matches :: Rule -> FilePath -> Bool
matches rule path = any (matchSegments (ruleSegments rule)) candidates
  where
    relative = splitDirectories (if null (ruleBase rule)
                                 then path
                                 else makeRelative (ruleBase rule) path)
    candidates
      | ruleAnchor rule = [relative]
      | '/' `elem` concat (ruleSegments rule) = tails relative
      | otherwise = [[last relative] | not (null relative)]

matchSegments :: [String] -> [String] -> Bool
matchSegments [] [] = True
matchSegments ("**":patterns) paths =
  matchSegments patterns paths || case paths of
    [] -> False
    _:_ -> matchSegments ("**":patterns) (tail paths)
matchSegments (patternPart:patterns) (pathPart:paths) =
  matchSegment patternPart pathPart && matchSegments patterns paths
matchSegments _ _ = False

matchSegment :: String -> String -> Bool
matchSegment [] [] = True
matchSegment ('*':patternPart) value =
  matchSegment patternPart value || case value of
    [] -> False
    _:_ -> matchSegment ('*':patternPart) (tail value)
matchSegment ('?':patternPart) (_:value) = matchSegment patternPart value
matchSegment (expected:patternPart) (actual:value) =
  expected == actual && matchSegment patternPart value
matchSegment _ _ = False

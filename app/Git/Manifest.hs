{-# LANGUAGE DeriveGeneric #-}
module Git.Manifest
  ( Manifest(..), Projection(..), Mapping(..), RecoveryInfo(..), buildManifest, writeManifest, readManifest
  , checkManifest, readMappings ) where

import Control.Monad (forM, forM_, unless)
import qualified Data.Aeson as A
import qualified Data.ByteString as B
import qualified Data.ByteString.Lazy as L
import Data.Char (isHexDigit)
import Data.List (isSubsequenceOf)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import GHC.Generics (Generic)
import Git.Read (localRefs)
import NoG
import NoG.Git (manifestPath, parents, separateScope)
import NoG.GitSync (projectParents)
import Paths (absolute)
import System.Directory (doesFileExist)
import System.FilePath
import Text.Read (readMaybe)

data Manifest = Manifest
  { mFormat :: String, mWorkspaceId :: String, mRootProject :: ProjectId
  , mAnchorProject :: ProjectId, mDepth :: Int, mIncludeRoot :: Bool, mIncludeAll :: Bool
  , mProjects :: [Projection], mCommits :: [Mapping], mRecovery :: Maybe RecoveryInfo } deriving (Generic,Eq)

data RecoveryInfo = RecoveryInfo
  { rFormat :: String, rPath :: FilePath, rGitBlob :: String } deriving (Generic,Eq)

data Projection = Projection
  { pId :: ProjectId, pPath :: FilePath, pParentId :: Maybe ProjectId
  , pBranch :: Branch, pPinned :: Bool, pProjectionWorkspaceId :: String
  , pBranchHeads :: M.Map Branch String, pSourceRefs :: M.Map Branch CommitId
  } deriving (Generic,Eq)

data Mapping = Mapping
  { cProjectId :: ProjectId, cProjectionCommit :: CommitId, cOriginCommit :: CommitId
  , cSourceCommit :: CommitId, cGitHash :: String, cParents :: [CommitId]
  , cGitParents :: [String] } deriving (Generic,Eq)

options :: A.Options
options = A.defaultOptions { A.fieldLabelModifier = A.camelTo2 '_' . drop 1 }

instance A.ToJSON RecoveryInfo where toJSON = A.genericToJSON options
instance A.FromJSON RecoveryInfo where parseJSON = A.genericParseJSON options
instance A.ToJSON Manifest where
  toJSON = A.genericToJSON (options { A.omitNothingFields = True })
instance A.FromJSON Manifest where parseJSON = A.genericParseJSON options
instance A.ToJSON Projection where toJSON = A.genericToJSON options
instance A.FromJSON Projection where parseJSON = A.genericParseJSON options
instance A.ToJSON Mapping where toJSON = A.genericToJSON options
instance A.FromJSON Mapping where parseJSON = A.genericParseJSON options

format :: String
format = "nog-separate-git-v2"

readMappings :: FilePath -> IO (M.Map CommitId String)
readMappings dir = do
  path <- absolute (dir </> ".git/nog-commits")
  exists <- doesFileExist path
  unless exists (fail "Missing .git/nog-commits. Re-export with nog export git --separate.")
  rows <- lines <$> readFile path
  pairs <- mapM (maybe (fail "Invalid .git/nog-commits") pure . readMaybe) rows
  let result = M.fromList pairs
  unless (M.size result == length pairs) (fail "Duplicate projection commit")
  pure result

buildManifest :: FilePath -> Repo -> ProjectId -> Int -> Bool -> Bool
              -> [(ProjectId,FilePath,Repo)] -> IO Manifest
buildManifest out source anchor depth includeRoot includeAll entries = do
  let original = M.fromList [((p,origin c),k) | (k,c) <- M.toList (graph source), p <- S.toList (changed c)]
  rows <- forM entries $ \(p,path,r) -> do
    hashes <- readMappings (out </> path)
    heads <- M.fromList <$> localRefs (out </> path)
    let sourceId k = original M.! (p,origin (graph r M.! k))
        refs = M.fromList [(b,sourceId k) | ((_,b),frame) <- M.toList (branches r),
                                            Just k <- [M.lookup p (tips frame)]]
        projection = Projection p path (parent (projects (working source) M.! p)) (active r p)
          (p /= root source && M.member p (selections source)) (workspace r) heads refs
        row k c = Mapping p k (origin c) (sourceId k) (hashes M.! k) (parents r k)
                    (map (hashes M.!) (parents r k))
    pure (projection,M.elems (M.mapWithKey row (graph r)))
  pure (Manifest format (workspace source) (root source) anchor depth includeRoot includeAll
          (map fst rows) (concatMap snd rows) Nothing)

writeManifest :: FilePath -> Manifest -> IO ()
writeManifest out manifest = do
  L.writeFile (out </> manifestPath) (A.encode manifest)
  saved <- readManifest out
  unless (saved == manifest) (fail "Export manifest verification failed")

readManifest :: FilePath -> IO Manifest
readManifest dir = do
  path <- absolute (dir </> manifestPath)
  exists <- doesFileExist path
  unless exists (fail "Missing nog-export.json. Re-export with nog export git --separate.")
  bytes <- B.readFile path
  case A.eitherDecodeStrict' bytes of
    Right m | mFormat m == format -> pure m
    _ -> fail "Invalid or legacy Git export manifest. Re-export with nog export git --separate (0.2.0 or newer)."

-- Check every path against the base before using it to access a worktree.
checkManifest :: Repo -> [String] -> Manifest -> Result ()
checkManifest r writers m = do
  let check ok err = unless ok (Left ("Invalid Git export provenance: " ++ err))
      ps = mProjects m
      location = projectLocation (working r)
      cs = mCommits m
      mapped = M.fromList [(cProjectionCommit c,c) | c <- cs]
      groups = M.fromListWith (++) [(cProjectId c,[c]) | c <- cs]
      validHash h = length h `elem` [40,64] && all isHexDigit h
  check (mWorkspaceId m `elem` (workspace r : writers) && mRootProject m == root r) "wrong base workspace"
  (scope,_) <- separateScope (mAnchorProject m) (if mIncludeAll m then Nothing else Just (mDepth m))
                              (mIncludeRoot m) r
  -- The base may have acquired new siblings since export. Leave them local.
  check (not (null ps) && [(pId p,pPath p) | p <- ps] `isSubsequenceOf` scope &&
         mIncludeRoot m == any ((== mAnchorProject m) . pId) ps) "project paths or scope differ from the base"
  check (M.size mapped == length cs && M.keysSet groups `S.isSubsetOf` S.fromList (map pId ps)) "commit list"
  forM_ ps $ \entry -> do
    let p = pId entry
        rows = M.findWithDefault [] p groups
        bySource = M.fromList [(cSourceCommit c,cGitHash c) | c <- rows]
        heads = pBranchHeads entry
    check (pParentId entry == parent (projects (working r) M.! p)) ("parent of " ++ location p)
    check (not (pPinned entry) || p /= root r) "the workspace root cannot be pinned"
    check (M.size bySource == length rows && S.size (S.fromList (M.elems bySource)) == length rows)
          ("ambiguous projected commits for " ++ location p)
    check (M.member (pBranch entry) heads && traverse (`M.lookup` bySource) (pSourceRefs entry) == Just heads)
          ("branch heads for " ++ location p)
    forM_ rows $ \c -> do
      let key = cSourceCommit c
      node <- maybe (Left ("Missing base commit " ++ show key)) Right (M.lookup key (graph r))
      check (S.member p (changed node) && origin node == cOriginCommit c && validHash (cGitHash c)
             && fst (cProjectionCommit c) == pProjectionWorkspaceId entry) ("origin for " ++ location p)
      prev <- maybe (Left "Missing projected parent") Right (mapM (`M.lookup` mapped) (cParents c))
      check (all ((== p) . cProjectId) prev && map cSourceCommit prev == projectParents r p key
             && map cGitHash prev == cGitParents c) ("parents for " ++ location p)

{-# LANGUAGE DeriveGeneric #-}
module NoG.Types where

import Control.Monad (unless)
import Data.Binary (Binary(..), Get, Put)
import qualified Data.ByteString as B
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as M
import Data.Set (Set)
import Data.Time (UTCTime)
import GHC.Generics (Generic)
import Text.Read (readMaybe)

type ProjectId = String
type Branch = String
type CommitId = (String, Int)
type Result = Either String
type Content = B.ByteString
type FileSystem = Map (ProjectId, FilePath) Content
type ProjectTree = Map ProjectId Project
type CommitGraph = Map CommitId Commit
type MergeParents = Map CommitId (ProjectId, [CommitId])
type BranchHeads = Map (ProjectId, Branch) Frame

data PinMode = Auto | Preserve | Inherit deriving (Eq, Show, Generic)

-- Workspace-local settings and the reversible overrides for the current
-- root branch travel through the same journal as branch selections.
data Config = Config
  { policies :: Map Branch (Map ProjectId Branch)
  , pinMode :: PinMode
  , priorPins :: Map ProjectId (Maybe Branch)
  } deriving (Eq, Show, Generic)

defaultConfig :: Config
defaultConfig = Config M.empty Auto M.empty

instance Binary PinMode
instance Binary Config

data Scope = Inherited | All deriving (Eq, Show, Generic)

data Project = Project { parent :: Maybe ProjectId, name :: String }
  deriving (Eq, Show, Generic)

-- Each project owns its local paths. Mounting a child changes no file keys.
data Snapshot = Snapshot
  { projects :: ProjectTree
  , files :: FileSystem
  } deriving (Eq, Show, Generic)

data Frame = Frame { tree :: Snapshot, tips :: Map ProjectId CommitId }
  deriving (Eq, Show, Generic)

data Commit = Commit
  { origin :: CommitId, previous :: Map ProjectId CommitId
  , changed :: Set ProjectId, recorded :: Frame
  , author :: String, timestamp :: UTCTime, message :: String
  } deriving (Eq, Show, Generic)

data Repo = Repo
  { root :: ProjectId, workspace :: String, serial :: Int
  , working :: Snapshot, base :: Frame, graph :: CommitGraph
  , branches :: BranchHeads
  , selections :: Map ProjectId Branch, detached :: Bool
  , mergeParents :: MergeParents
  , config :: Config, updateSource :: Maybe Int
  } deriving (Show, Generic)

-- A transient callback marker is not part of repository identity.
instance Eq Repo where
  a == b = root a == root b && workspace a == workspace b && serial a == serial b
        && working a == working b && base a == base b && graph a == graph b
        && mergeParents a == mergeParents b && config a == config b
        && branches a == branches b && selections a == selections b && detached a == detached b

instance Binary Project
instance Binary Snapshot
instance Binary Frame
-- The update source only exists during a locked workspace callback.
-- Keep the original v1 field order and never serialize that source.
putV1 :: Repo -> Put
putV1 r = do
  put (root r, workspace r, serial r, working r, base r)
  put (graph r, branches r, selections r, detached r)

getV1 :: Get Repo
getV1 = do
  (p,ns,n,s,f) <- get
  (g,bs,pins,d) <- get
  pure (Repo p ns n s f g bs pins d M.empty defaultConfig Nothing)

instance Binary Repo where
  put r = putV1 r >> put (mergeParents r) >> put (config r)
  get = do
    r <- getV1
    extra <- get
    settings <- get
    pure r { mergeParents = extra, config = settings }

instance Binary Commit where
  put c = put (origin c, previous c, changed c, recorded c, author c,
               show (timestamp c), message c)
  get = do
    (o,prev,ids,f,a,t,m) <- get
    case readMaybe t of
      Nothing -> fail "Invalid timestamp"
      Just stamp -> pure (Commit o prev ids f a stamp m)

require :: Bool -> String -> Result ()
require ok err = unless ok (Left err)

lookupE :: Ord k => k -> Map k v -> Result v
lookupE k = maybe (Left "Unknown identifier") Right . M.lookup k

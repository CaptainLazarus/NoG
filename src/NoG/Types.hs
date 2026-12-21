{-# LANGUAGE DeriveGeneric #-}
module NoG.Types where

import Control.Monad (unless)
import Data.Binary (Binary(..))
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

data Project = Project { parent :: Maybe ProjectId, name :: String }
  deriving (Eq, Show, Generic)

-- Each project owns its local paths. Mounting a child changes no file keys.
data Snapshot = Snapshot
  { projects :: Map ProjectId Project
  , files :: Map (ProjectId, FilePath) String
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
  , working :: Snapshot, base :: Frame, graph :: Map CommitId Commit
  , branches :: Map (ProjectId, Branch) Frame
  , selections :: Map ProjectId Branch, detached :: Bool
  , updateSource :: Maybe Int
  } deriving (Eq, Show, Generic)

instance Binary Project
instance Binary Snapshot
instance Binary Frame
-- The update source only exists during a locked workspace callback.
-- Keep the original v1 field order and never serialize that source.
instance Binary Repo where
  put r = do
    put (root r, workspace r, serial r, working r, base r)
    put (graph r, branches r, selections r, detached r)
  get = do
    (p,ns,n,s,f) <- get
    (g,bs,pins,d) <- get
    pure (Repo p ns n s f g bs pins d Nothing)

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

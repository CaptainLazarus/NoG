{-# LANGUAGE DeriveGeneric #-}
module NoG.Storage (encodeRepo, decodeRepo, validateRepo) where

import Control.Monad (unless, forM_)
import Data.Array (Array, (!), bounds, inRange, listArray)
import Data.Binary (Binary, get, put)
import Data.Binary.Get (Get, runGetOrFail)
import Data.Binary.Put (runPut)
import NoG.Types (defaultConfig, ProjectTree, MergeParents, Snapshot(..), Frame(..), Commit(..), Repo(..))
import qualified Data.ByteString.Lazy as L
import qualified Data.ByteString.Lazy.Char8 as C
import qualified Data.ByteString as B
import NoG.CommitGraph (validateGraph, validateRefs)
import NoG.Branch (validateSelections)
import NoG.Config (validateConfig)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import NoG
import NoG.Path (reserved)
import GHC.Generics (Generic)
import Text.Read (readMaybe)
import Data.Time (UTCTime)
import Data.Char (ord)

v1, v2, v3, v4 :: L.ByteString
v1 = C.pack "NoG-v1\n"
v2 = C.pack "NoG-v2\n"
v3 = C.pack "NoG-v3\n"
v4 = C.pack "NoG-v4\n"

-- The in-memory model stays content-addressable at the storage boundary. A
-- snapshot records an integer into one repository-wide content table instead
-- of serializing the same bytes once per historical snapshot.
data StoredSnapshot = StoredSnapshot ProjectTree (M.Map (ProjectId,FilePath) Int)
  deriving (Generic)
data StoredFrame = StoredFrame StoredSnapshot (M.Map ProjectId CommitId)
  deriving (Generic)
data StoredCommit = StoredCommit CommitId (M.Map ProjectId CommitId) (S.Set ProjectId)
  StoredFrame String String String
  deriving (Generic)
data StoredRepo = StoredRepo String String Int StoredSnapshot StoredFrame
  (M.Map CommitId StoredCommit) (M.Map (ProjectId,Branch) StoredFrame)
  (M.Map ProjectId Branch) Bool MergeParents (Maybe Int)
  deriving (Generic)

instance Binary StoredSnapshot
instance Binary StoredFrame
instance Binary StoredCommit
instance Binary StoredRepo

-- v1/v2 used boxed String payloads. Keep a decoding-only representation so an
-- existing workspace can be opened and rewritten in the compact v3 format.
data LegacySnapshot = LegacySnapshot ProjectTree (M.Map (ProjectId,FilePath) String)
  deriving (Generic)
data LegacyFrame = LegacyFrame LegacySnapshot (M.Map ProjectId CommitId)
  deriving (Generic)
data LegacyCommit = LegacyCommit CommitId (M.Map ProjectId CommitId) (S.Set ProjectId)
  LegacyFrame String String String
  deriving (Generic)
data LegacyRepo = LegacyRepo String String Int LegacySnapshot LegacyFrame
  (M.Map CommitId LegacyCommit) (M.Map (ProjectId,Branch) LegacyFrame)
  (M.Map ProjectId Branch) Bool MergeParents (Maybe Int)
  deriving (Generic)

instance Binary LegacySnapshot
instance Binary LegacyFrame
instance Binary LegacyCommit
instance Binary LegacyRepo

getLegacyV1 :: Get LegacyRepo
getLegacyV1 = do
  (p,ns,n,w,b) <- get
  (g,bs,pins,d) <- get
  pure (LegacyRepo p ns n w b g bs pins d M.empty Nothing)

getLegacyV2 :: Get LegacyRepo
getLegacyV2 = do
  LegacyRepo p ns n w b g bs pins d _ source <- getLegacyV1
  merges <- get
  pure (LegacyRepo p ns n w b g bs pins d merges source)

legacyBytes :: String -> Content
legacyBytes = B.pack . map (fromIntegral . ord)

restoreLegacySnapshot :: LegacySnapshot -> Snapshot
restoreLegacySnapshot (LegacySnapshot ps fs) = Snapshot ps (M.map legacyBytes fs)

restoreLegacyFrame :: LegacyFrame -> Frame
restoreLegacyFrame (LegacyFrame s ts) = Frame (restoreLegacySnapshot s) ts

restoreLegacyRepo :: LegacyRepo -> Result Repo
restoreLegacyRepo (LegacyRepo p ns n w b gs bs pins d merges source) = do
  graph' <- M.traverseWithKey restoreCommit gs
  let branches' = M.map restoreLegacyFrame bs
  pure (Repo p ns n (restoreLegacySnapshot w) (restoreLegacyFrame b)
        graph' branches' pins d merges defaultConfig source)
  where
    restoreCommit _ (LegacyCommit o prev ids frame a t m) = do
      stamp <- maybe (Left "Invalid timestamp") Right (readMaybe t :: Maybe UTCTime)
      pure (Commit o prev ids (restoreLegacyFrame frame) a stamp m)

snapshots :: Repo -> [Snapshot]
snapshots r = working r : tree (base r) :
  [ tree (recorded c) | c <- M.elems (graph r) ] ++
  [ tree f | f <- M.elems (branches r) ]

storedSnapshot :: M.Map Content Int -> Snapshot -> StoredSnapshot
storedSnapshot ids s = StoredSnapshot (projects s) (M.map (ids M.!) (files s))

storedFrame :: M.Map Content Int -> Frame -> StoredFrame
storedFrame ids f = StoredFrame (storedSnapshot ids (tree f)) (tips f)

storedRepo :: Repo -> ([Content], StoredRepo)
storedRepo r =
  let contents = S.toList (S.fromList [ value | s <- snapshots r, value <- M.elems (files s) ])
      ids = M.fromList (zip contents [0..])
      frame = storedFrame ids
      storedCommit c = StoredCommit (origin c) (previous c) (changed c) (frame (recorded c))
          (author c) (show (timestamp c)) (message c)
      sr = StoredRepo (root r) (workspace r) (serial r)
             (storedSnapshot ids (working r)) (frame (base r))
             (M.map storedCommit (graph r)) (M.map frame (branches r))
             (selections r) (detached r) (mergeParents r) (updateSource r)
  in (contents, sr)

-- Keep the wire format as a list. Index it once per repository so all
-- working, historical and branch frames share constant-time lookups.
type ContentTable = Array Int Content

restoreSnapshot :: ContentTable -> StoredSnapshot -> Result Snapshot
restoreSnapshot contents (StoredSnapshot ps fs) = Snapshot ps <$> traverse resolve fs
  where
    resolve i
      | inRange (bounds contents) i = Right (contents ! i)
      | otherwise = Left "Invalid content reference"

restoreFrame :: ContentTable -> StoredFrame -> Result Frame
restoreFrame contents (StoredFrame s ts) = Frame <$> restoreSnapshot contents s <*> pure ts

restoreRepo :: [Content] -> StoredRepo -> Result Repo
restoreRepo values (StoredRepo p ns n w b gs bs pins d merges source) = do
  let contents = listArray (0, length values - 1) values
  working' <- restoreSnapshot contents w
  base' <- restoreFrame contents b
  graph' <- M.traverseWithKey (\_ (StoredCommit o prev ids frame a t m) -> do
              stamp <- maybe (Left "Invalid timestamp") Right (readMaybe t :: Maybe UTCTime)
              recorded' <- restoreFrame contents frame
              pure (Commit o prev ids recorded' a stamp m)) gs
  branches' <- M.traverseWithKey (\_ frame -> restoreFrame contents frame) bs
  pure (Repo p ns n working' base' graph' branches' pins d merges defaultConfig source)

encodeRepo :: Repo -> L.ByteString
encodeRepo r =
  let (contents, stored) = storedRepo r
      body = put contents >> put stored
  in if config r == defaultConfig
       then v3 <> runPut body
       else v4 <> runPut (body >> put (config r))

decodeRepo :: L.ByteString -> Result Repo
decodeRepo bytes = do
  let (header,body) = L.splitAt (L.length v1) bytes
      decodeWith parser = case runGetOrFail parser body of
        Right (rest,_,value) | L.null rest -> Right value
        _ -> Left "Malformed or incomplete NoG state"
      compact = do
        contents <- get
        stored <- get
        settings <- if header == v4 then get else pure defaultConfig
        pure (contents,stored,settings)
  r <- if header `elem` [v3,v4] then do
         (contents,stored,settings) <- decodeWith compact
         repo <- restoreRepo contents stored
         pure repo { config = settings }
       else do
         unless (header `elem` [v1,v2]) (Left "Unknown NoG storage format")
         decodeWith (if header == v1 then getLegacyV1 else getLegacyV2) >>= restoreLegacyRepo
  validateRepo r
  pure r

validateRepo :: Repo -> Result ()
validateRepo r = do
  let nodes = graph r
      check condition err = unless condition (Left err)
      snapshot s = do
        validate (root r) s
        let paths = map name (M.elems (projects s)) ++ map snd (M.keys (files s))
        check (all (not . reserved) paths)
              "Reserved metadata path"
      frame f = do
        snapshot (tree f)
        validateRefs nodes (tips f)
        check (M.keysSet (tips f) `S.isSubsetOf` M.keysSet (projects (tree f))) "Dangling project"
  snapshot (working r)
  validateSelections r
  validateConfig r
  validateGraph (mergeParents r) nodes
  check (not (null (workspace r)) && serial r >= 0 && serial r < maxBound) "Invalid workspace"
  if M.null nodes then check (M.null (projects (tree (base r))) && M.null (files (tree (base r)))
                           && M.null (tips (base r))) "Invalid initial frame"
                  else frame (base r)
  forM_ (M.toList (branches r)) $ \((p,b),f) -> do
    frame f
    check (not (null b) && M.member p (projects (tree f))) "Invalid branch"
  forM_ (M.toList nodes) $ \(k,c) -> do
    check (fst k /= workspace r || snd k <= serial r) "Invalid commit number"
    frame (recorded c)

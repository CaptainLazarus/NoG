module NoG.Storage (encodeRepo, decodeRepo, validateRepo) where

import Control.Monad (unless, forM_)
import Data.Binary (encode, get)
import Data.Binary.Get (runGetOrFail)
import Data.Binary.Put (runPut)
import NoG.Types (putV1, getV1)
import qualified Data.ByteString.Lazy as L
import qualified Data.ByteString.Lazy.Char8 as C
import qualified Data.ByteString as B
import NoG.CommitGraph (validateGraph, validateRefs)
import NoG.Branch (validateSelections)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import NoG
import NoG.Path (reserved)

v1, v2 :: L.ByteString
v1 = C.pack "NoG-v1\n"
v2 = C.pack "NoG-v2\n"

encodeRepo :: Repo -> L.ByteString
encodeRepo r
  | M.null (mergeParents r) = v1 <> runPut (putV1 r)
  | otherwise = v2 <> encode r

decodeRepo :: L.ByteString -> Result Repo
decodeRepo bytes = do
  let (header,body) = L.splitAt (L.length v1) bytes
  unless (header == v1 || header == v2) (Left "Unknown NoG storage format")
  case runGetOrFail (if header == v1 then getV1 else get) body of
    Right (rest,_,r) | L.null rest -> validateRepo r >> pure r
    _ -> Left "Malformed or incomplete NoG state"

validateRepo :: Repo -> Result ()
validateRepo r = do
  let nodes = graph r
      check condition err = unless condition (Left err)
      snapshot s = do
        validate (root r) s
        let paths = map name (M.elems (projects s)) ++ map snd (M.keys (files s))
        check (all (not . reserved) paths)
              "Reserved metadata path"
        check (all (B.all (<= 255)) (M.elems (files s))) "Disk content must be byte strings"
      frame f = do
        snapshot (tree f)
        validateRefs nodes (tips f)
        check (M.keysSet (tips f) `S.isSubsetOf` M.keysSet (projects (tree f))) "Dangling project"
  snapshot (working r)
  validateSelections r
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

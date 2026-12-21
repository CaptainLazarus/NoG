module NoG.Storage (encodeRepo, decodeRepo, validateRepo) where

import Control.Monad (unless, forM_)
import Data.Binary (encode, decodeOrFail)
import qualified Data.ByteString.Lazy as L
import qualified Data.ByteString.Lazy.Char8 as C
import Data.Graph (stronglyConnComp, SCC(..))
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import NoG
import System.FilePath (splitDirectories)

magic :: L.ByteString
magic = C.pack "NoG-v1\n"

encodeRepo :: Repo -> L.ByteString
encodeRepo r = magic <> encode r

decodeRepo :: L.ByteString -> Result Repo
decodeRepo bytes = do
  unless (magic `L.isPrefixOf` bytes) (Left "Unknown NoG storage format")
  case decodeOrFail (L.drop (L.length magic) bytes) of
    Right (rest,_,r) | L.null rest -> validateRepo r >> pure r
    _ -> Left "Malformed or incomplete NoG state"

validateRepo :: Repo -> Result ()
validateRepo r = do
  let nodes = graph r
      check condition err = unless condition (Left err)
      snapshot s = do
        validate (root r) s
        let paths = map name (M.elems (projects s)) ++ map snd (M.keys (files s))
        check (all (all (`notElem` [".git",".nog"]) . splitDirectories) paths)
              "Reserved metadata path"
        check (all (all (<= '\255')) (files s)) "Disk content must be byte strings"
      refs pointers = forM_ (M.toList pointers) $ \(p,k) ->
        check (maybe False (S.member p . changed) (M.lookup k nodes)) "Invalid history pointer"
      frame f = do
        snapshot (tree f)
        refs (tips f)
        check (M.keysSet (tips f) `S.isSubsetOf` M.keysSet (projects (tree f))) "Dangling project"
      acyclic (AcyclicSCC _) = True
      acyclic _ = False
  snapshot (working r)
  let pins = selections r
  check (if detached r then M.null pins else M.member (root r) pins) "Invalid root selection"
  forM_ (M.toList pins) $ \(p,b) -> do
    check (M.member p (projects (working r)) && not (null b)) "Invalid branch selection"
    check (M.member (p,b) (branches r) || (M.null nodes && p == root r && b == "main"))
          "Unknown selected branch"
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
    refs (previous c)
  check (all acyclic (stronglyConnComp [((),k,M.elems (previous c)) | (k,c) <- M.toList nodes]))
        "Cycle in commit graph"

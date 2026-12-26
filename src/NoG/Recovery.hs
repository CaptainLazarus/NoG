-- A recovery archive stores the complete validated repository, including
-- historical project membership. Only flat conversion metadata is portable.
module NoG.Recovery (Archive(..), Permissions, encodeArchive, decodeArchive, requireComplete) where

import Control.Monad (unless)
import Data.Binary (encode, decodeOrFail)
import qualified Data.ByteString as B
import qualified Data.ByteString.Lazy as L
import qualified Data.ByteString.Lazy.Char8 as C
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import NoG
import NoG.Path (reserved, validPath)
import NoG.Storage (encodeRepo, decodeRepo)
import System.FilePath (takeFileName)

type Permissions = M.Map (ProjectId,FilePath) String

data Archive = Archive Repo Permissions [(FilePath,B.ByteString)] L.ByteString deriving Eq

requireComplete :: Repo -> ProjectId -> [ProjectId] -> Result ()
requireComplete r anchor selected =
  unless (anchor == root r && S.fromList selected == M.keysSet (projects (working r)))
    (Left "Recovery requires a complete workspace-root export. Use --separate --root --all.")

header :: L.ByteString
header = C.pack "NoG-recovery-v1\n"

encodeArchive :: Archive -> L.ByteString
encodeArchive (Archive r modes metadata manifest) = header <> encode (encodeRepo r, modes, metadata, manifest)

decodeArchive :: L.ByteString -> Result Archive
decodeArchive bytes = do
  let (version,payload) = L.splitAt (L.length header) bytes
  unless (version == header) (Left "Unsupported recovery archive version")
  (state,modes,metadata,manifest) <- case decodeOrFail payload of
    Right (rest,_,value) | L.null rest -> Right value
    _ -> Left "Malformed recovery archive"
  r <- decodeRepo state
  unless (working r == tree (base r) && not (detached r) &&
          M.member (root r,active r (root r)) (branches r) && encodeRepo r == state)
    (Left "Invalid recovery repository state")
  unless (M.keysSet modes == M.keysSet (files (working r)) &&
          all (`elem` ["100644","100755"]) modes) (Left "Invalid recovery file modes")
  let names = map fst metadata
      safe path = validPath path && not (reserved path) && takeFileName path == path
  unless (all safe names && S.size (S.fromList names) == length names)
    (Left "Invalid recovery metadata paths")
  pure (Archive r modes metadata manifest)

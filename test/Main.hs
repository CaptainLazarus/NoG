{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE DeriveGeneric #-}
module Main where

import NoG
import NoG.Git (separateScope, Source(..), Revision(..))
import NoG.GitSync (Update(..), syncGit, projectParents)
import NoG.Recovery (Archive(..), encodeArchive, decodeArchive, requireComplete)
import Workspace (checkWorkspace)
#ifdef TEST_FSYNC
import Durability (checkDurability)
#endif
import NoG.Storage
import Control.Monad (unless, forM_, foldM)
import Data.Either (isLeft)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import qualified Data.ByteString.Char8 as B
import qualified Data.ByteString.Lazy as L
import Data.Time (UTCTime)
import Data.Binary (Binary)
import qualified Data.Binary as Binary
import Data.Binary.Put (runPut)
import qualified Data.ByteString.Lazy.Char8 as LC
import GHC.Generics (Generic)
import Test.QuickCheck hiding (Result, label, collect)
import System.Exit (exitFailure)

require :: Bool -> String -> Result ()
require ok err = unless ok (Left err)

check :: String -> Bool -> Result ()
check = flip require

reopen :: Repo -> Result Repo
reopen = decodeRepo . encodeRepo

now :: UTCTime
now = read "2026-12-21 00:00:00 UTC"

save :: ProjectId -> Repo -> Result Repo
save p = commit p Inherited "Tester" now "change"

put :: ProjectId -> String -> Repo -> Result Repo
put p value = editFile p "code" (Just (B.pack value))

fixture :: Result Repo
fixture = newRepo "local" "r" "Research"
  >>= initProject "r" "p" "PwCC"
  >>= initProject "p" "a" "Parser"
  >>= initProject "p" "b" "Benchmarks"
  >>= initProject "r" "c" "CubeSat"
  >>= put "a" "initial" >>= put "c" "initial" >>= save "r"

type OldProjectTree = M.Map ProjectId Project
type OldMergeParents = M.Map CommitId (ProjectId,[CommitId])

data OldSnapshot = OldSnapshot OldProjectTree (M.Map (ProjectId,FilePath) String)
  deriving (Generic)
data OldFrame = OldFrame OldSnapshot (M.Map ProjectId CommitId)
  deriving (Generic)
data OldCommit = OldCommit CommitId (M.Map ProjectId CommitId) (S.Set ProjectId)
  OldFrame String String String
  deriving (Generic)
data OldRepo = OldRepo String String Int OldSnapshot OldFrame
  (M.Map CommitId OldCommit) (M.Map (ProjectId,Branch) OldFrame)
  (M.Map ProjectId Branch) Bool OldMergeParents (Maybe Int)
  deriving (Generic)

instance Binary OldSnapshot
instance Binary OldFrame
instance Binary OldCommit
instance Binary OldRepo

oldContent :: Content -> String
oldContent = map (toEnum . fromEnum) . B.unpack

oldSnapshot :: Snapshot -> OldSnapshot
oldSnapshot s = OldSnapshot (projects s) (M.map oldContent (files s))

oldFrame :: Frame -> OldFrame
oldFrame f = OldFrame (oldSnapshot (tree f)) (tips f)

oldCommit :: Commit -> OldCommit
oldCommit c = OldCommit (origin c) (previous c) (changed c) (oldFrame (recorded c))
  (author c) (show (timestamp c)) (message c)

oldRepo :: Repo -> OldRepo
oldRepo r = OldRepo (root r) (workspace r) (serial r) (oldSnapshot (working r))
  (oldFrame (base r)) (M.map oldCommit (graph r)) (M.map oldFrame (branches r))
  (selections r) (detached r) (mergeParents r) Nothing

oldState :: String -> Repo -> L.ByteString
oldState header r = LC.pack header <> runPut (let
  OldRepo p ns n w b g bs pins detachedFlag merges _ = oldRepo r
  in do
    Binary.put (p, ns, n, w, b)
    Binary.put (g, bs, pins, detachedFlag)
    if header == "NoG-v2\n" then Binary.put merges else pure ())

checkStorage :: Repo -> Result ()
checkStorage r = do
  emptyRepo <- newRepo "empty" "root" "Empty"
  check "empty content table" (reopen emptyRepo == Right emptyRepo)
  let contents = [B.pack [byte,'\0','\255'] | byte <- ['\0'..'\255']]
      add repo (i,bytes) = editFile "a" ("file-" ++ show i) (Just bytes) repo
  many <- foldM add r (zip [0::Int ..] contents) >>= save "r"
  modified <- switch "a" "topic" many >>= put "a" "changed" >>= save "a"
  configured <- setPolicy "release" "a" "topic" modified
  forM_ [modified,configured] $ \repo -> do
    loaded <- reopen repo
    check "content references changed bytes or history" (repo == loaded && encodeRepo loaded == encodeRepo repo)
  -- A v3 payload starts with the table and working snapshot. Replace its
  -- sole reference without depending on byte offsets in later frames.
  one <- newRepo "one" "root" "One" >>= put "root" "content"
  let prefix i = "NoG-v3\n" <> Binary.encode (["content"] :: [Content]) <>
                 Binary.encode (root one,workspace one,serial one) <>
                 Binary.encode (projects (working one)) <>
                 Binary.encode (M.singleton ("root" :: ProjectId,"code" :: FilePath) (i :: Int))
      bytes = encodeRepo one
  check "unexpected v3 test fixture" (L.isPrefixOf (prefix 0) bytes)
  forM_ [-1,1,maxBound] $ \i ->
    check "accepted invalid content reference"
      (decodeRepo (prefix i <> L.drop (L.length (prefix 0)) bytes) == Left "Invalid content reference")

checkConfig :: Repo -> Result ()
checkConfig r = do
  pinned <- switch "a" "topic" r
  let settings = config pinned
      rules targets = settings { policies = M.singleton "release" targets }
      saved p b = settings { priorPins = M.singleton p b }
      invalid =
        [ settings { policies = M.singleton "" (M.singleton "a" "main") }
        , rules M.empty, rules (M.singleton "r" "main")
        , rules (M.singleton "" "main"), rules (M.singleton "a" "")
        , saved "r" Nothing, saved "b" Nothing, saved "a" (Just "unknown")
        ]
  forM_ invalid $ \bad ->
    check ("accepted malformed settings " ++ show bad) (isLeft (reopen pinned { config = bad }))
  -- On disk, maps are length-prefixed key/value pairs. A duplicate key
  -- could otherwise be listed twice while only one value is retrievable.
  let mapping = ("release" :: Branch,M.singleton ("a" :: ProjectId) ("topic" :: Branch))
      body = "NoG-v4\n" <> L.drop 7 (encodeRepo pinned)
      payload pairs = body <> Binary.encode pairs <> Binary.encode Auto <> Binary.encode (priorPins settings)
      valid = payload [mapping]
  check "invalid v4 fixture" (decodeRepo valid == setPolicy "release" "a" "topic" pinned)
  forM_ [payload [mapping,mapping],L.init valid,valid <> "trailing"] $ \bad ->
    check "accepted malformed configuration bytes" (isLeft (decodeRepo bad))
  recordedPolicy <- setPolicy "ship" "a" "topic" pinned >>= switch "r" "ship"
  past <- checkout ("local",1) recordedPolicy >>= reopen
  check "checkout retained temporary pins or lost policies"
    (M.null (priorPins (config past)) && policies (config past) == policies (config recordedPolicy))
  (without,_) <- detach "outside" "p" "Tester" now recordedPolicy
  absent <- reopen without
  check "absent policy target was ignored" (isLeft (switch "r" "ship" absent))
  check "absent project label" (projectLocation (working absent) "a" == "@a")

checkPolicies :: Repo -> Result ()
checkPolicies r = do
  let value repo = M.lookup "code" (localFiles (working repo) "a")
  stable <- switch "a" "stable" r >>= put "a" "stable" >>= save "a" >>= inherit "a"
  settings <- setPolicy "shipping" "a" "stable" stable >>= setPolicy "testing" "a" "main"
  missing <- setPolicy "shipping" "b" "shipping" settings
  check "switch manufactured a missing policy target" (isLeft (branch "r" "shipping" missing))
  check "policy targeted the root" (isLeft (setPolicy "shipping" "r" "main" settings))
  moved <- renameProject "a" "Reader" settings >>= moveProject "a" "c" >>= save "r"
  selected <- branch "r" "shipping" moved >>= reopen
  check "policy lost moved identity" (projectPaths (working selected) M.! "a" == "CubeSat/Reader"
    && value selected == Just "stable")
  check "policy allowed manual override" (isLeft (inherit "a" selected) &&
    isLeft (switch "a" "other" selected))
  restored <- unsetPolicy "shipping" Nothing selected >>= reopen >>= switch "r" "main"
  check "lost inheritance after removing active policy" (selections restored == selections moved &&
    working restored == working moved)
  pinned <- switch "a" "private" settings >>= put "a" "private" >>= save "a" >>= switch "c" "other"
  release <- switch "r" "shipping" pinned >>= reopen
  check "unrelated pin changed" (active release "c" == "other" && value release == Just "stable")
  testing <- switch "r" "testing" release >>= reopen
  check "second policy did not override first" (value testing == Just "initial")
  back <- switch "r" "main" testing
  check "lost original pins" (selections back == selections pinned && working back == working pinned)
  nested <- switch "p" "dev" settings >>= inherit "p" >>= setPolicy "shipping" "p" "dev"
            >>= switch "r" "shipping" >>= reopen
  check "nested policy order" (active nested "p" == "dev" && active nested "a" == "stable")
  unpinned <- switch "r" "main" nested
  check "nested restoration" (selections unpinned == selections r && working unpinned == working r)
  configured <- setPinMode Inherit pinned >>= reopen
  copy <- extract "copy" "p" configured >>= reopen
  check "inherit only changed pin labels" (value copy == Just "initial" &&
    selections copy == M.singleton "p" "main")
  reselected <- switch "p" "away" copy >>= switch "p" "main"
  check "inherit retained a mixed branch frame" (working reselected == working copy)
  check "copied workspace settings" (config copy == config r)
  (parentRepo,child) <- detachWithPins Preserve "standalone" "p" "Tester" now configured
  check "preserve dropped nested pin" (active child "a" == "private" && value child == Just "private")
  forced <- attachWithPins Preserve "r" child "Tester" now parentRepo >>= reopen
  check "preserve lost equal root pin" (M.lookup "p" (selections forced) == Just "main")
  inherited <- attach "r" child "Tester" now parentRepo >>= reopen
  check "configured attach ignored inheritance" (value inherited == Just "initial" &&
    selections inherited == selections parentRepo)
  automatic <- attachWithPins Auto "r" child "Tester" now parentRepo >>= reopen
  check "auto did not override configuration" (selections automatic == selections pinned)
  alternate <- switch "p" "away" copy >>= put "a" "away" >>= save "p"
  joined <- attachWithPins Inherit "r" alternate "Tester" now parentRepo >>= reopen
  check "inheriting root selected wrong bytes" (value joined == Just "initial")
  away <- switch "p" "away" joined
  check "inherit discarded other branches" (value away == Just "away")

checkModel :: Result ()
checkModel = do
  r <- fixture
  checkStorage r
  checkConfig r
  checkSync r
  checkPolicies r
  let rejects = isLeft . reopen
  check "unknown pin" (rejects r { selections = M.insert "ghost" "dev" (selections r) })
  check "empty selection" (rejects r { selections = M.singleton "r" "" })
  check "missing root selection" (rejects r { selections = M.empty })
  check "detached pins" (rejects r { detached = True })
  check "missing branch head" (rejects r { selections = M.singleton "r" "missing" })
  let loop c = c { previous = tips (recorded c) }
  check "cycle in history" (rejects r { graph = M.map loop (graph r) })
  seeded <- switch "p" "dev" r >>= inherit "p"
  copy <- extract "copy" "p" seeded
  advanced <- switch "p" "dev" seeded >>= put "a" "local" >>= save "a" >>= inherit "p"
  retained <- attach "r" copy "Tester" now advanced >>= switch "p" "dev"
  check "older import rewound dev" (localFiles (working retained) "a" == M.singleton "code" "local")
  newer <- switch "p" "dev" copy >>= put "a" "remote" >>= save "a" >>= switch "p" "main"
  fast <- attach "r" newer "Tester" now seeded >>= switch "p" "dev"
  check "newer import ignored" (localFiles (working fast) "a" == M.singleton "code" "remote")
  check "divergent dev overwritten" (isLeft (attach "r" newer "Tester" now advanced))
  check "cycle" (isLeft (moveProject "p" "a" r))
  check "collision" (isLeft (renameProject "p" "CubeSat" r))
  check "traversal" (isLeft (editFile "p" "../x" (Just "") r))
  check "empty" (isLeft (save "r" r))
  dirty <- put "a" "parser" r >>= put "c" "sat"
  local <- save "p" dirty
  check "sibling edit lost" (working local == working dirty && tree (base local) /= working local)
  check "dirty checkout" (isLeft (checkout ("local",1) local))
  both <- commit "r" All "Tester" now "both" dirty
  check "shared commit" (all (\p -> history p both == Right [("local",1),("local",2)]) ["a","p","c","r"])
  pendingMove <- moveProject "a" "c" both
  check "move rewrote local files" (files (working pendingMove) == files (working both))
  check "move rewrote history" (graph pendingMove == graph both && base pendingMove == base both)
  moved <- save "r" pendingMove
  check "moved history" (history "a" moved == Right [("local",1),("local",2),("local",3)])
  past <- checkout ("local",1) moved
  check "restore" (working past == working r && graph past == graph moved)
  alt <- branch "r" "experiment" past >>= put "a" "fork" >>= save "a"
  back <- switch "r" "main" alt
  check "branch isolation" (working back == working moved)
  dev <- override "p" "dev" r >>= put "a" "dev" >>= put "c" "other" >>= save "r"
  check "override ignored" (working dev /= tree (base dev))
  saved <- commit "r" All "Tester" now "include" dev
  rel <- switch "r" "release" saved
  check "pin" (active rel "a" == "dev" && active rel "c" == "release")
  mainR <- switch "r" "main" rel >>= inherit "p"
  check "inherit" (localFiles (working mainR) "a" == localFiles (working r) "a")
  roundTrip <- switch "r" "release" mainR >>= switch "r" "main"
  check "pin leaked into main" (working roundTrip == working mainR)
  (parentRepo,child) <- detach "remote" "p" "Tester" now both
  checkRecovery parentRepo
  projected <- extractProject "project" "p" both
  check "project projection excludes descendants" (M.keys (projects (working projected)) == ["p"] &&
    M.null (files (working projected)))
  check "separate depth counts project edges"
    (separateScope "r" (Just 1) False both ==
      Right ([("c","CubeSat"),("p","PwCC")], ["PwCC/Benchmarks","PwCC/Parser"]))
  check "separate output creates ancestors first"
    (separateScope "p" Nothing True both ==
      Right ([("p",""),("b","Benchmarks"),("a","Parser")], []))
  check "empty separate selection" (isLeft (separateScope "p" (Just 0) False both))
  collision <- editFile "p" "nog-export.json/info" (Just "tracked") both >>= save "p"
  check "manifest blocks a directory at the anchor only"
    (isLeft (separateScope "p" Nothing True collision) &&
     separateScope "r" Nothing True collision == separateScope "r" Nothing True both)
  mountConflict <- renameProject "p" "nog-export.json/subproject" both >>= save "r"
  check "manifest blocks a project mount" (isLeft (separateScope "r" Nothing False mountConflict))
  parser <- extractProject "parser" "a" both
  parserHistory <- history "a" parser
  check "projected tips preserve source mode lookup keys"
    (map (origin . (graph parser M.!)) parserHistory == [("local",1),("local",2)] &&
     all (\k -> M.lookup "a" (tips (recorded (graph parser M.! k))) == Just k) parserHistory)
  check "privacy" (all (M.notMember "c" . projects . tree . recorded) (graph child))
  updated <- put "a" "remote" child >>= save "a"
  joined <- attach "r" updated "Tester" now parentRepo
  check "binary round trip" (decodeRepo (encodeRepo joined) == Right joined)
  check "legacy v1 migration" (decodeRepo (oldState "NoG-v1\n" joined) == Right joined)
  check "legacy v2 migration" (decodeRepo (oldState "NoG-v2\n" joined) == Right joined)
  check "attach" (M.lookup "PwCC/Parser/code" (filesystem (working joined)) == Just "remote")
  check "origins" (history "a" joined == Right [("local",1),("local",2),("remote",3)])
  check "reattach inherits" (active joined "p" == "main" && M.notMember "p" (selections joined))
  other <- put "a" "other" child >>= save "a"
  check "same id conflict" (isLeft (attach "r" other "Tester" now joined))
  conflict <- put "a" "local" both >>= save "a"
  check "divergence did not identify the project"
    (attach "r" updated "Tester" now conflict == Left "Divergent project histories for PwCC/Parser on main")
  promoted <- editFile "r" "src/main" (Just "text") r
  promoted' <- initProject "r" "src" "src" promoted
  check "promotion" (filesystem (working promoted') == filesystem (working promoted))

checkRecovery :: Repo -> Result ()
checkRecovery r = do
  let modes = M.map (const "100755") (files (working r))
      archive = Archive r modes [("p.bundle",B.pack ['\0','\255'])] "manifest"
      bytes = encodeArchive archive
      invalid entry = isLeft (decodeArchive (encodeArchive entry))
  requireComplete r (root r) (M.keys (projects (working r)))
  require (isLeft (requireComplete r (root r) [root r])) "recovery accepted a partial export"
  require (decodeArchive bytes == Right archive) "recovery lost historical membership or metadata"
  require (all (isLeft . decodeArchive) [L.drop 1 bytes,L.init bytes,bytes <> "extra"])
          "recovery accepted a malformed archive"
  require (invalid (Archive r M.empty [] "") &&
           invalid (Archive r modes [("../state","bad")] "") &&
           invalid (Archive r modes [("dup","1"),("dup","2")] ""))
          "recovery accepted incomplete modes or unsafe metadata"

checkSync :: Repo -> Result ()
checkSync r = do
  let rev h ps value = Revision h ps "Ada" now h (M.singleton "code" value) M.empty
      original = ("local",1)
      first = rev "initial" [] "initial"
      incoming = [first,rev "left" ["initial"] "left",rev "right" ["initial"] "right",
                  rev "merge" ["left","right"] "merged"]
      update p h nodes edits = Update (Source p p "main" [("main",h)] nodes)
                                (M.singleton "initial" original) edits
      inputs = [update "a" "merge" incoming [],update "c" "initial" [first] []]
  (next,index) <- syncGit "writer" inputs r
  require (workspace next == "writer" && serial next == 3 && M.size (graph next) == 4 &&
           index M.! ("a","initial") == original && index M.! ("c","initial") == original)
          "sync duplicated a shared origin"
  require (projectParents next "a" ("writer",3) == [("writer",1),("writer",2)] &&
           localFiles (working next) "c" == localFiles (working r) "c")
          "sync changed a sibling or dropped a merge parent"
  (repeated,_) <- syncGit "repeated" inputs next
  require (serial repeated == 0 && graph repeated == graph next && base repeated == base next &&
           branches repeated == branches next && decodeRepo (encodeRepo repeated) == Right repeated)
          "sync is not idempotent"
  (ahead,_) <- syncGit "ahead" [update "a" "initial" [first] []] next
  require (base ahead == base next) "sync rewound newer local head"
  local <- put "a" "local" r >>= save "a"
  require (isLeft (syncGit "bad" inputs local)) "sync accepted divergence"
  require (isLeft (syncGit "bad" [update "a" "initial" [rev "initial" [] "fake"] []] r))
          "sync accepted conflicting provenance"
  (pending,_) <- syncGit "pending" [update "a" "initial" [first] [("code",Nothing)]] r
  require (base pending == base r && M.null (localFiles (working pending) "a") &&
           isLeft (syncGit "dirty" inputs pending)) "sync mishandled pending changes"

propertyRun :: (Repo -> Result ()) -> Property
propertyRun test = case fixture >>= test of
  Left err -> counterexample err False
  Right () -> property True

properties :: [(String, Property)]
properties =
  [ ("generated project trees", forAll (resize 14 (listOf (chooseInt (0,100)))) $ \choices ->
      propertyRun $ \r -> do
        let add acc (i,n) = do
              let owner = M.keys (projects (working acc)) !! (n `mod` M.size (projects (working acc)))
                  ident = "nested" ++ show i
              initProject owner ident ident acc >>= put ident ident
        generated <- foldM add r (zip [1::Int ..] choices)
        saved <- put "r" "root" generated >>= save "r"
        (rest,part) <- detach "copy" "p" "Tester" now saved
        restored <- attach "r" part "Tester" now rest
        require (working restored == working saved && history "p" restored == history "p" saved) "nested round trip")
  , ("move preserves earlier commits", forAll (elements ["a","b"]) $ \q -> propertyRun $ \r -> do
      moved <- moveProject q "c" r >>= save "r"
      old <- checkout ("local",1) moved
      require (history q moved == Right [("local",1),("local",2)] && working old == working r) "move")
  , ("override isolation", forAll (listOf1 (elements ['0'..'9'])) $ \v -> propertyRun $ \r -> do
      child <- override "p" "experiment" r >>= put "a" v >>= save "a"
      other <- switch "r" "release" child >>= put "c" v >>= save "r"
      original <- switch "r" "main" other >>= inherit "p"
      require (working original == working r && active other "p" == "experiment") "branch leak")
  , ("rename and restore", forAll (listOf1 (elements ['a'..'z'])) $ \label -> propertyRun $ \r -> do
      s <- renameProject "p" label r >>= save "r"
      old <- checkout ("local",1) s
      require (working old == working r && history "a" r == history "a" s) "identity")
  , ("detach and reattach", forAll arbitrary $ \v -> propertyRun $ \r -> do
      x <- put "a" v r >>= save "r"
      (rest,child) <- detach "child" "p" "Tester" now x
      y <- attach "r" child "Tester" now rest
      require (working x == working y && history "p" x == history "p" y) "round trip")
  , ("independent edits", forAll arbitrary $ \v -> propertyRun $ \r -> do
      a <- put "a" v r >>= put "c" "change" >>= save "c"
      require (localFiles (tree (base a)) "a" == localFiles (working r) "a") "scope")
  ]

main :: IO ()
main = do
  either fail pure checkModel
  putStrLn "filesystem lifecycle and recovery"
  checkWorkspace now
#ifdef TEST_FSYNC
  checkDurability now
#endif
  forM_ properties $ \(labelText,prop) -> do
    putStrLn labelText
    result <- quickCheckWithResult stdArgs { maxSuccess = 200 } prop
    unless (isSuccess result) exitFailure

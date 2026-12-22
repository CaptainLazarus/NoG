{-# LANGUAGE ForeignFunctionInterface #-}
{-# LANGUAGE OverloadedStrings #-}
module Durability (checkDurability) where

import Control.Exception (bracket)
import Control.Monad (forM, forM_, unless, when, (>=>))
import qualified Data.ByteString.Lazy as L
import Data.Either (isLeft)
import qualified Data.Map.Strict as M
import Data.Time (UTCTime)
import Foreign.C.Types (CInt(..))
import NoG
import NoG.Storage (decodeRepo, encodeRepo)
import NoG.Workspace
import System.Directory
import System.Exit (ExitCode(..))
import System.FilePath ((</>))
import System.Posix.Process
import System.Posix.Temp (mkdtemp)

foreign import ccall unsafe "arm_sync_fault" arm :: CInt -> CInt -> IO ()

interruptAt :: String -> CInt -> CInt -> IO (Result Repo) -> IO Bool
interruptAt context n mode operation = do
  pid <- forkProcess $ do
    arm n mode
    outcome <- operation
    exitImmediately (if isLeft outcome then ExitFailure 82 else ExitSuccess)
  status <- getProcessStatus True False pid
  let complete = status == Just (Exited ExitSuccess)
      expected = if mode == 2 then 82 else 80
  unless (complete || status == Just (Exited (ExitFailure expected)))
    (fail (context ++ " unexpected exit " ++ show status))
  pure complete

-- Kill the child immediately before/after each fsync, then inject EIO at
-- each call. The first uninterrupted run identifies the end of the sequence.
checkDurability :: UTCTime -> IO ()
checkDurability now = do
  tmp <- getTemporaryDirectory
  forM_ ["init","track","commit","change","checkout","recovery"] $ \scenario -> do
    counts <- forM [0..2] $ \mode -> do
      let run = either fail pure
          save = commit "r" All "Tester" now "save"
          put f v = editFile "r" f (Just v)
          attempt n = do
            let context = show (scenario,mode,n)
            when (n > 100) (fail context)
            finished <- bracket (mkdtemp (tmp </> "nog-sync-")) removePathForcibly $ \dir -> do
              if scenario == "init" then do
                let rootDir = dir </> "nested/workspace"
                    initDisk = initWorkspace rootDir "sync" "r" "Root"
                complete <- interruptAt context n mode initDisk
                published <- doesPathExist (rootDir </> ".nog")
                when (complete && not published) (fail (context ++ " missing workspace"))
                actual <- (if published then openWorkspace rootDir else initDisk) >>= run
                unless (Right actual == newRepo "sync" "r" "Root") (fail context)
                pure complete
              else do
                let update = updateWorkspace dir
                    path = (dir </>)
                _ <- initWorkspace dir "sync" "r" "Root" >>= run
                initial <- update (put "a" "old" >=> put "gone" "old" >=> save) >>= run
                let change = put "a" "new" >=> editFile "r" "gone" Nothing
                             >=> put "sub/new" "new" >=> save
                later <- run (change initial)
                (before,after,operation) <- case scenario of
                  "track" -> do
                    writeFile (path "extra") "data"
                    tracked <- run (put "extra" "data" initial)
                    pure (initial,tracked,trackFile dir "r" "extra")
                  "commit" -> do
                    writeFile (path "a") "edited"
                    dirty <- run (put "a" "edited" initial)
                    saved <- run (save dirty)
                    pure (dirty,saved,update save)
                  "change" -> pure (initial,later,update change)
                  "checkout" -> do
                    _ <- update change >>= run
                    target <- run (checkout ("sync",1) later)
                    pure (later,target,update (checkout ("sync",1)))
                  _ -> do
                    L.writeFile (path ".nog/pending") (encodeRepo later)
                    writeFile (path "a") "new"
                    removeFile (path "gone")
                    createDirectory (path "sub")
                    writeFile (path "sub/new") "new"
                    pure (initial,initial,openWorkspace dir)
                complete <- interruptAt context n mode operation
                stored <- L.readFile (path ".nog/state") >>= run . decodeRepo
                unless (scenario /= "track" || not complete || stored == after)
                  (fail (context ++ " missing tracked file"))
                actual <- openWorkspace dir >>= run
                unless (actual == after || (not complete && actual == before))
                  (fail (context ++ " mixed workspace"))
                forM_ ["a","gone","sub/new"] $ \f -> do
                  exists <- doesPathExist (path f)
                  unless (exists == M.member f (filesystem (working actual)))
                    (fail (context ++ " unexpected path " ++ f))
                pending <- doesPathExist (path ".nog/pending")
                when pending (fail (context ++ " journal retained"))
                pure complete
            if finished then do
              when (n < 4) (fail (context ++ " fsync interception missing"))
              pure (n-1)
            else attempt (n+1)
      attempt 1
    case counts of
      [before,after,errors] | before == after && before == errors ->
        putStrLn (scenario ++ " sync points: " ++ show before)
      _ -> fail (scenario ++ " missed sync failure: " ++ show counts)

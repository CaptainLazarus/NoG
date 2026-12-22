module Timing (timed) where

import Data.Time.Clock.POSIX (getPOSIXTime)
import System.Environment (lookupEnv)

-- Keep timing diagnostics out of normal command output. Set NOG_TIMINGS=1 to
-- print phase durations while investigating a slow conversion.
timed :: String -> IO a -> IO a
timed label action = do
  enabled <- lookupEnv "NOG_TIMINGS"
  if enabled /= Just "1" then action else do
    start <- getPOSIXTime
    result <- action
    end <- getPOSIXTime
    putStrLn ("[timing] " ++ label ++ ": " ++ show (realToFrac (end - start) :: Double) ++ "s")
    pure result

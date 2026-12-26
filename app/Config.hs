module Config (configCommand, configUsage, transferArgs) where

import Control.Monad (forM_, void)
import Data.List (sortOn)
import qualified Data.Map.Strict as M
import NoG
import Paths (project, relative)

configUsage :: String
configUsage = unlines
  [ "Usage: nog config [list]"
  , "       nog config get pins | set pins MODE | unset pins"
  , "       nog config set policy BRANCH PATH TARGET"
  , "       nog config get policy BRANCH PATH"
  , "       nog config unset policy BRANCH [PATH]"
  , "List shows the transfer mode, then mappings by policy and project path."
  , "MODE is auto (default), preserve or inherit."
  , "Policy changes apply on the next root branch selection."
  ]

modeName :: PinMode -> String
modeName Auto = "auto"
modeName Preserve = "preserve"
modeName Inherit = "inherit"

parseMode :: String -> IO PinMode
parseMode value = case filter ((== value) . modeName) [Auto,Preserve,Inherit] of
  [mode] -> pure mode
  _ -> fail "Expected pins mode auto, preserve or inherit"

transferArgs :: PinMode -> String -> [String] -> IO (PinMode,FilePath)
transferArgs fallback usage args = case args of
  [path] | path /= "--pins" -> pure (fallback,path)
  ["--pins",value,path] | path /= "--pins" -> withMode value path
  [path,"--pins",value] | path /= "--pins" -> withMode value path
  _ -> fail usage
  where
    withMode value path = do
      mode <- parseMode value
      pure (mode,path)

configCommand :: FilePath -> Repo -> ((Repo -> Result Repo) -> IO Repo) -> [String] -> IO ()
configCommand dir r update args = case args of
  [] -> list
  ["list"] -> list
  ["get","pins"] -> putStrLn pins
  ["set","pins",value] -> parseMode value >>= save . setPinMode
  ["unset","pins"] -> save (setPinMode Auto)
  ["set","policy",b,path,target] -> do
    p <- resolve path
    save (setPolicy b p target)
  ["get","policy",b,path] -> do
    p <- resolve path
    maybe (fail ("No mapping for " ++ location p ++ " in policy " ++ b)) putStrLn
          (M.lookup b rules >>= M.lookup p)
  ["unset","policy",b] -> save (unsetPolicy b Nothing)
  ["unset","policy",b,path] -> resolve path >>= save . unsetPolicy b . Just
  _ -> fail configUsage
  where
    save = void . update
    resolve path = relative dir path >>= project r
    pins = modeName (pinMode (config r))
    rules = policies (config r)
    location = projectLocation (working r)
    list = do
      putStrLn ("pins " ++ pins)
      forM_ (M.toList rules) $ \(b,targets) ->
        forM_ (sortOn (location . fst) (M.toList targets)) $ \(p,target) ->
          putStrLn (unwords ["policy",b,location p,target])

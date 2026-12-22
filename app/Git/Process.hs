module Git.Process (command, git, decode, encode, line) where

import Control.Monad (unless)
import qualified Data.ByteString.Char8 as B
import Data.List (isPrefixOf)
import qualified Data.Text as T
import qualified Data.Text.Encoding as UTF
import System.Environment (getEnvironment)
import System.Exit (ExitCode(..))
import System.Process

-- Do not inherit GIT_DIR, index overrides, tracing or other repository state.
command :: FilePath -> [String] -> IO CreateProcess
command dir args = do
  vars <- filter (not . isPrefixOf "GIT_" . fst) <$> getEnvironment
  let opts = ["--no-optional-locks","--no-replace-objects","-c","core.fsmonitor=false",
              "-c","core.hooksPath=/dev/null","-c","gc.auto=0","-c","maintenance.auto=false"]
  pure (proc "git" (opts ++ args)) { cwd = Just dir, std_in = NoStream, std_out = CreatePipe,
    env = Just ([("GIT_CONFIG_NOSYSTEM","1"),("GIT_CONFIG_GLOBAL","/dev/null"),
                 ("GIT_NO_LAZY_FETCH","1"),("GIT_TERMINAL_PROMPT","0")] ++ vars) }

git :: FilePath -> [String] -> IO B.ByteString
git dir args = do
  cmd <- command dir args
  withCreateProcess cmd $ \_ output _ ph -> do
    out <- maybe (fail "Missing Git output pipe") pure output
    bytes <- B.hGetContents out
    code <- waitForProcess ph
    unless (code == ExitSuccess) (fail ("Git " ++ head args ++ " failed in " ++ dir))
    pure bytes

decode :: B.ByteString -> IO String
decode = either (const (fail "Git names and messages must use UTF-8")) (pure . T.unpack) . UTF.decodeUtf8'

encode :: String -> B.ByteString
encode = UTF.encodeUtf8 . T.pack

line :: FilePath -> [String] -> IO String
line dir args = takeWhile (/= '\n') <$> (git dir args >>= decode)

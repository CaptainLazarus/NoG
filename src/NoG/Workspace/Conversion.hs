{-# LANGUAGE CPP, ForeignFunctionInterface #-}
module NoG.Workspace.Conversion (publishCopy) where

#ifdef linux_HOST_OS
import System.FilePath (takeDirectory, (</>))
import System.Directory (listDirectory,removeDirectoryRecursive,removeDirectory)
import qualified System.Posix.Files as P
import Control.Monad (when, unless)
import Control.Exception (bracketOnError)
import Foreign.C (CString, CInt(..), throwErrnoIfMinus1_)
import GHC.Foreign (withCString)
import GHC.IO.Encoding (getFileSystemEncoding)
import NoG.Workspace.Durability (syncPath)
import System.Posix.Temp (mkdtemp)

-- RENAME_NOREPLACE also protects an empty destination created during conversion.
foreign import ccall unsafe "renameat2" renameNoReplace :: CInt -> CString -> CInt -> CString -> CInt -> IO CInt

-- Both tools write extra metadata beyond the normal NoG journal.
syncCopy :: FilePath -> IO ()
syncCopy path = do
  entry <- P.getSymbolicLinkStatus path
  when (P.isDirectory entry) (listDirectory path >>= mapM_ (syncCopy . (path </>)))
  unless (P.isDirectory entry || P.isRegularFile entry) (fail "Unexpected output type")
  syncPath path

publishCopy :: FilePath -> (FilePath -> IO ()) -> IO ()
publishCopy dest write = do
  let parentDir = takeDirectory dest
  bracketOnError (mkdtemp (parentDir </> ".nog-convert-")) removeDirectoryRecursive $ \stage -> do
    let output = stage </> "result"
    write output
    syncCopy output
    enc <- getFileSystemEncoding
    withCString enc output $ \a -> withCString enc dest $ \b ->
      throwErrnoIfMinus1_ "publish conversion" (renameNoReplace (-100) a (-100) b 1)
    syncPath parentDir
    removeDirectory stage
#else
publishCopy :: FilePath -> (FilePath -> IO ()) -> IO ()
publishCopy _ _ = fail "Safe no-replace publishing requires Linux"
#endif

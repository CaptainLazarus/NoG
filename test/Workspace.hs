module Workspace (checkWorkspace) where

import Control.Exception (bracket, bracket_)
import Control.Monad (unless, void, when, (>=>))
import qualified Data.ByteString as B
import qualified Data.ByteString.Lazy as L
import Data.Either (isLeft)
import qualified Data.Map.Strict as M
import Data.Time (UTCTime)
import NoG
import NoG.Storage
import NoG.Workspace
import System.Directory
import System.FilePath
import System.IO (withFile, IOMode(AppendMode))
import GHC.IO.Handle.Lock (LockMode(ExclusiveLock), hLock)
import System.Posix.Files (fileAccess, setFileMode)
import System.Posix.Temp (mkdtemp)

checkWorkspace :: UTCTime -> IO ()
checkWorkspace now = do
  tmp <- getTemporaryDirectory
  bracket (mkdtemp (tmp </> "nog-test-")) removePathForcibly $ \dir -> do
    let path = (dir </>)
        run action = action >>= either fail pure
        update = run . updateWorkspace dir
        reopen = run (openWorkspace dir)
        assert msg condition = unless condition (fail msg)
        reject msg action = action >>= assert msg . isLeft
        save p = commit p Inherited "Tester" now "disk"
        write f = B.writeFile (path f)
        expect f bytes = B.readFile (path f) >>= assert f . (== bytes)
        original = B.pack [0..255]
        edited = B.pack [255,0,10]
        first = ("disk",1)
    void (run (initWorkspace dir "disk" "r" "Research"))
    reject "duplicate init" (initWorkspace dir "other" "x" "X")
    withFile (path ".nog/lock") AppendMode $ \h -> do
      hLock h ExclusiveLock
      reject "lock contention" (openWorkspace dir)
    reject "reserved path" (trackFile dir "r" ".nog/state")
    write "notes" original
    write "readme" edited
    void (run (trackFile dir "r" "readme"))
    void (update (initProject "r" "a" "lib/A" >=> initProject "r" "b" "B"))
    write "lib/A/code" original
    write "B/code" original
    void (run (trackFile dir "a" "code"))
    void (run (trackFile dir "b" "code"))
    initial <- update (save "r")
    reopen >>= assert "initial reopen" . (== initial)
    removeFile (path ".nog/manifest")
    run (inspectWorkspace dir) >>= assert "inspection changed state" . (== initial)
    doesPathExist (path ".nog/manifest") >>= assert "inspection created cache" . not
    void (run (inspectWorkspaceStatus dir))
    cache <- B.readFile (path ".nog/manifest")
    write "lib/A/code" edited
    inspected <- run (inspectWorkspace dir)
    assert "inspection missed edit" (M.lookup "lib/A/code" (filesystem (working inspected)) == Just edited)
    expect ".nog/manifest" cache
    write "B/code" edited
    reject "stale snapshot overwrote edits" (updateWorkspace dir (const (Right initial)))
    expect "lib/A/code" edited
    expect "B/code" edited
    scoped <- update (save "a")
    reopen >>= assert "sibling edit" . (== scoped)
    assert "scope" (localFiles (tree (base scoped)) "b" == localFiles (working initial) "b")
    reject "dirty checkout" (updateWorkspace dir (checkout first))
    expect "B/code" edited
    void (update (save "b"))
    later <- update (renameProject "a" "C" >=> save "r")
    expect "C/code" edited
    write "lib/A/code" original
    reject "untracked collision" (updateWorkspace dir (checkout first))
    expect "C/code" edited
    expect "lib/A/code" original
    removeFile (path "lib/A/code")
    createFileLink (path "notes") (path "lib/A/code")
    reject "symlink" (updateWorkspace dir (checkout first))
    removeFile (path "lib/A/code")
    -- B/code is replaced first. Failure writing C/code must restore B/code.
    bracket_ (setFileMode (path "C") 0o500) (setFileMode (path "C") 0o700) $ do
      privileged <- fileAccess (path "C") False True False
      when privileged (putStrLn "Skipping permission failure under privileged user")
      unless privileged (reject "failed checkout" (updateWorkspace dir (checkout first)))
    expect "B/code" edited
    reopen >>= assert "failed write changed state" . (== later)
    expected <- either fail pure (checkout first later)
    L.writeFile (path ".nog/pending") (encodeRepo expected)
    write "B/code" B.empty
    reject "recovery overwrote external edit" (openWorkspace dir)
    expect "B/code" B.empty
    write "B/code" original
    reopen >>= assert "interrupted checkout" . (== later)
    expect "B/code" edited
    void (update (checkout first))
    restored <- reopen
    assert "checkout state" (restored == expected && base restored == base initial &&
      graph restored == graph later && M.notMember "C/code" (filesystem (working restored)))
    doesPathExist (path "C/code") >>= assert "stale file" . not
    expect "lib/A/code" original
    expect "B/code" original
    expect "notes" original
    expect "readme" edited
    void (update (switch "r" "main"))
    expect "C/code" edited
    removeFile (path "B/code")
    write "C/code" original
    void (update (save "a"))
    write "B/code" original
    recreated <- reopen
    assert "recreated sibling missing" (localFiles (working recreated) "b" == localFiles (working initial) "b")
    removeFile (path "B/code")
    void (update (save "b"))
    void (update (checkout ("disk",serial later)))
    expect "B/code" edited
    void (update (switch "r" "main"))
    doesPathExist (path "B/code") >>= assert "deleted file restored" . not
    write ".nog/state" edited
    reject "malformed metadata" (openWorkspace dir)
    expect "notes" original
    expect "C/code" original

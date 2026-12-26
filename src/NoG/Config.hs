module NoG.Config (setPolicy, unsetPolicy, setPinMode, validateConfig) where

import Control.Monad (forM_)
import qualified Data.Map.Strict as M
import NoG.Snapshot (projectLocation)
import NoG.Types

setPolicy :: Branch -> ProjectId -> Branch -> Repo -> Result Repo
setPolicy b p target r = do
  require (p /= root r && M.member p (projects (working r))) "Select a descendant project"
  require (not (null b || null target)) "Empty policy or target branch"
  let settings = config r
      rules = M.insertWith M.union b (M.singleton p target) (policies settings)
  pure r { config = settings { policies = rules } }

unsetPolicy :: Branch -> Maybe ProjectId -> Repo -> Result Repo
unsetPolicy b project r = do
  let settings = config r
      rules = policies settings
  targets <- maybe (Left ("Unknown policy " ++ b)) Right (M.lookup b rules)
  forM_ project $ \p -> require (M.member p targets)
    ("No mapping for " ++ projectLocation (working r) p ++ " in policy " ++ b)
  let remaining = maybe M.empty (`M.delete` targets) project
      next = if M.null remaining then M.delete b rules else M.insert b remaining rules
  pure r { config = settings { policies = next } }

setPinMode :: PinMode -> Repo -> Result Repo
setPinMode mode r = Right r { config = (config r) { pinMode = mode } }

validateConfig :: Repo -> Result ()
validateConfig r = do
  -- Inactive rules can name a branch that has not been created yet or a
  -- project that is absent on the current branch. Resolve them on entry.
  let settings = config r
  -- The binary map decoder assumes distinct, ascending keys. Check that
  -- assumption before trusting lookups in workspace-provided maps.
  require (M.valid (policies settings) && M.valid (priorPins settings)) "Invalid configuration keys"
  forM_ (M.toList (policies settings)) $ \(b,targets) -> do
    require (M.valid targets && not (null b || M.null targets)) "Invalid branch policy"
    forM_ (M.toList targets) $ \(p,target) ->
      require (p /= root r && not (null p || null target)) "Invalid policy mapping"
  forM_ (M.toList (priorPins settings)) $ \(p,prior) -> do
    require (p /= root r && M.member p (selections r)) "Invalid policy override"
    forM_ prior $ \b -> require (M.member (p,b) (branches r)) "Missing saved pin"

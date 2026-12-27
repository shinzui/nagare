-- | A stored context's validated name, and where nagare keeps its files.
module Nagare.Target.ContextName
  ( ContextName
  , mkContextName
  , contextNameText
  , defaultContextName
  , nagareConfigDir
  , nagareStateDir
  , contextsDir
  , contextFilePath
  , currentContextPath
  , contextStateDirName
  )
where

import Data.Char (isAsciiLower, isAsciiUpper, isDigit)
import Data.Text (Text)
import Data.Text qualified as T
import Nagare.Dsl.Prelude hiding ((<.>))
import System.Environment (lookupEnv)
import System.FilePath ((<.>), (</>))

-- | The name of a stored context. It is used verbatim as a filename
-- (@<name>.env@) and as the value of the @current-context@ pointer, so it is
-- restricted to a single safe path segment: non-empty, and composed only of
-- ASCII letters, digits, '-', '_', and '.', with no '/', no leading '.', and
-- not "." or "..". 'mkContextName' is the only way to build one.
newtype ContextName = ContextName Text
  deriving stock (Eq, Ord, Show)

contextNameText :: ContextName -> Text
contextNameText (ContextName t) = t

defaultContextName :: ContextName
defaultContextName = ContextName "default"

mkContextName :: Text -> Either Text ContextName
mkContextName raw
  | T.null raw = Left "context name must not be empty"
  | T.any (== '/') raw = Left "context name must not contain '/'"
  | raw == "." || raw == ".." = Left "context name must not be '.' or '..'"
  | T.isPrefixOf "." raw = Left "context name must not start with '.'"
  | T.all isSafe raw = Right (ContextName raw)
  | otherwise = Left "context name may use only letters, digits, '-', '_', '.'"
  where
    isSafe c = isAsciiLower c || isAsciiUpper c || isDigit c || c `elem` ['-', '_', '.']

-- | The nagare user-level config root: @${XDG_CONFIG_HOME:-$HOME/.config}/nagare@.
-- An unset OR empty XDG_CONFIG_HOME falls back to @$HOME/.config@, matching shell
-- @${VAR:-default}@. With HOME also unset, the root is relative @.config/nagare@;
-- callers that touch the store should set HOME or XDG_CONFIG_HOME.
nagareConfigDir :: IO FilePath
nagareConfigDir = do
  xdg <- lookupEnv "XDG_CONFIG_HOME"
  home <- lookupEnv "HOME"
  let base = case xdg of
        Just p | not (null p) -> p
        _ -> maybe ".config" (</> ".config") home
  pure (base </> "nagare")

-- | The nagare user-level state root: @${XDG_STATE_HOME:-$HOME/.local/state}/nagare@.
-- EP-90 uses this for per-context Pulumi backend and home directories.
nagareStateDir :: IO FilePath
nagareStateDir = do
  xdg <- lookupEnv "XDG_STATE_HOME"
  home <- lookupEnv "HOME"
  let base = case xdg of
        Just p | not (null p) -> p
        _ -> maybe ".local/state" (</> ".local" </> "state") home
  pure (base </> "nagare")

contextsDir :: IO FilePath
contextsDir = (</> "contexts") <$> nagareConfigDir

contextFilePath :: ContextName -> IO FilePath
contextFilePath name = do
  dir <- contextsDir
  pure (dir </> T.unpack (contextNameText name) <.> "env")

currentContextPath :: IO FilePath
currentContextPath = (</> "current-context") <$> nagareConfigDir

-- | The per-context Pulumi-state directory name. EP-87 reserves this hook; EP-90
-- owns the absolute backend path, stack naming, and config projection.
contextStateDirName :: ContextName -> Text
contextStateDirName = contextNameText

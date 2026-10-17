-- | The checks of the configuration against the project, before the tool
-- generates the workflow.
module HaskellGha.Workflow.Validate
  ( -- * Validation
    validateWorkflow
  ) where

import Control.Monad
import Data.Foldable
import Data.List qualified as L
import Data.Maybe
import Data.Text qualified as T
import Distribution.Pretty
import Distribution.Version
import System.FilePath
import Yamlet
import Yamlet.Syntax

import HaskellGha.Check
import HaskellGha.Command.Options
import HaskellGha.Config
import HaskellGha.Path
import HaskellGha.Project
import HaskellGha.Project.Ghc
import HaskellGha.Yaml

-- | Check that the workflow can be generated from the configuration and the
-- project.
validateWorkflow
  :: Options
  -> ConfigSource
  -> Config
  -> Project
  -> [T.Text]
  -- ^ The ids of the steps that the tool makes in the build job.
  -> Check ()
validateWorkflow opts source config project stepIds = do
  checkOs
  checkRange (map (.ghc) project.matrix) config.ghc
  traverse_ checkGhcValue (combinationValues "ghc" combinations)
  checkDependencies
  for_ config.doctest.value $ \d -> do
    checkRange entries d.ghc
    traverse_ checkSkip d.skipPackages
  traverse_ checkImport project.imports
  when (config.buildFrom == BuildFromTarballs) $
    traverse_ checkInside project.packages
  traverse_ checkHLintPath (foldMap (.paths) config.hlint.value)
  traverse_ checkHookId (config.hooks.afterSetup ++ config.hooks.afterBuild)
  where
    -- The entries of the workflow.
    entries :: [GhcEntry]
    entries = map (.ghc) (selectGhc config.ghc.value project).matrix

    axisText :: [GhcEntry] -> String
    axisText es = L.intercalate ", " (map (T.unpack . entryText) es)

    combinations :: [[(T.Text, Located T.Text)]]
    combinations = config.matrix.value.include ++ config.matrix.value.exclude

    -- An error at a value of the configuration, with its position.
    failureAt :: Offset -> String -> Check ()
    failureAt off msg = traverse_ failure (sourceErrors source [(off, msg)])

    -- The error is at the value of the key in the configuration file.
    checkOs :: Check ()
    checkOs = case config.os of
      OsLinux -> pure ()
      OsMacos ->
        traverse_
          linuxOnly
          [ ("container", isJust config.container.value, "a macOS runner cannot run a job container")
          , ("apt", not (null config.apt), "a macOS runner has no apt")
          , ("services", isJust config.services.value, "a macOS runner cannot run service containers")
          , ("fourmolu", isJust config.fourmolu.value, ownJob "fourmolu")
          , ("hlint", isJust config.hlint.value, ownJob "HLint")
          ]
      where
        linuxOnly :: (T.Text, Bool, String) -> Check ()
        linuxOnly (key, used, reason) =
          when used $
            traverse_
              (\v -> failureAt v.offset (reason ++ ". Remove the key, or set os: linux."))
              (field key source.document.root)

        ownJob :: String -> String
        ownJob job =
          "the "
            ++ job
            ++ " job does not depend on the operating system, so it belongs in the Linux workflow"

    -- The action gets the path on the runner, where only the repository exists.
    checkHLintPath :: Located HLintPath -> Check ()
    checkHLintPath p
      | leadsOut (opts.projectDir </> path) =
          failureAt p.offset $
            "the path "
              ++ path
              ++ " is not in the repository. Give a path relative to the project directory."
      | otherwise = pure ()
      where
        path :: FilePath
        path = T.unpack p.value.value

    -- GitHub rejects a workflow if two steps of a job have the same id. It
    -- compares the ids without case (the StringComparer.OrdinalIgnoreCase of
    -- IdBuilder.cs in actions/runner), and an id has only ASCII characters.
    checkHookId :: MappingNode -> Check ()
    checkHookId s = case stringField "id" s.value of
      Just i
        | Just own <- L.find (\t -> T.toLower t == T.toLower i.value) stepIds ->
            failureAt i.offset $
              "the build job already has a step with the id "
                ++ T.unpack own
                ++ (if own == i.value then "" else ", and GitHub compares the ids without case")
                ++ ". Give the hook step another id."
      _ -> pure ()

    -- cabal fetches an import from a URL. It reads a local file on the runner,
    -- where only the repository exists, and the copy of the source tarballs
    -- does not contain it.
    checkImport :: Import -> Check ()
    checkImport i
      | isUrl i.target = pure ()
      | leadsOut (opts.projectDir </> i.target) =
          failure $
            i.location
              ++ "the imported file "
              ++ i.target
              ++ " is not in the repository. Give a path relative to the project directory."
      | config.buildFrom == BuildFromTarballs =
          failure $
            i.location
              ++ "the workflow builds the source tarballs in a copy of the project directory, and the copy does not contain the imported file "
              ++ i.target
              ++ ". Set build-from: checkout in the configuration."
      | otherwise = pure ()

    -- The unpack step keeps the path of each package relative to the project
    -- directory, so a path with .. leads out of the copy.
    checkInside :: Package -> Check ()
    checkInside p
      | leadsAbove p.directory =
          failure $
            "Package "
              ++ p.name
              ++ " is in "
              ++ p.directory
              ++ ", outside the project directory, but the workflow builds the source tarballs in a copy of the project directory. Set build-from: checkout in the configuration."
      | otherwise = pure ()

    -- A range that includes no matrix entry turns its feature off without any
    -- sign in the workflow, e.g. ==10.0 for the series 10.0.
    checkRange :: [GhcEntry] -> Located VersionRange -> Check ()
    checkRange es r = do
      traverse_
        (either (failureAt r.offset) (const (pure ())) . decideRange name r.value)
        es
      when (all (\e -> decide r.value e == Excluded) es)
        $ failureAt r.offset
        $ name
          ++ " includes no GHC version of the matrix, which contains only "
          ++ axisText es
      where
        name :: String
        name = "the range " ++ prettyShow r.value

    checkSkip :: Located T.Text -> Check ()
    checkSkip p
      | T.unpack p.value `elem` map (.name) project.packages = pure ()
      | otherwise = failureAt p.offset $ "the project has no local package " ++ T.unpack p.value

    -- The tool makes the dependencies axis only for both. Otherwise the name is
    -- free for an axis of the user.
    checkDependencies :: Check ()
    checkDependencies
      | config.dependencies == DependenciesBoth = do
          traverse_ ownAxis [a.offset | a <- config.matrix.value.axes, a.value == "dependencies"]
          traverse_ value (combinationValues "dependencies" combinations)
      | "dependencies" `elem` map (.value) config.matrix.value.axes = pure ()
      | otherwise =
          traverse_ noAxis (combinationValues "dependencies" config.matrix.value.exclude)
      where
        ownAxis :: Offset -> Check ()
        ownAxis off =
          failureAt
            off
            "the tool makes the dependencies axis for dependencies: both, so the matrix must not contain it"

        value :: Located T.Text -> Check ()
        value v
          | v.value `elem` ["newest", "oldest"] = pure ()
          | otherwise =
              failureAt v.offset $
                "dependencies "
                  ++ T.unpack v.value
                  ++ " is not in the dependencies axis, which contains only newest, oldest"

        noAxis :: Located T.Text -> Check ()
        noAxis v =
          failureAt
            v.offset
            "the matrix has no dependencies axis. Set dependencies: both to add it."

    checkGhcValue :: Located T.Text -> Check ()
    checkGhcValue v
      | v.value `elem` map entryText entries = pure ()
      | otherwise =
          failureAt v.offset $
            "GHC "
              ++ T.unpack v.value
              ++ " is not in the ghc axis, which contains only "
              ++ axisText entries

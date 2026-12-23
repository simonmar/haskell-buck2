-- | Writing the files that the compile tool and the worker produce besides
-- GHC's own outputs: a module's .abi file, and its buck2 dep file.
module DepFile (writeDepFiles) where

import Control.Monad (filterM, forM, unless)
import Data.List (isPrefixOf)
import qualified Data.Map.Strict as M
import qualified Data.Set as Set
import System.Directory (canonicalizePath, doesFileExist, getCurrentDirectory)
import System.FilePath (dropExtension, makeRelative, normalise, takeDirectory, takeFileName, (<.>), (</>))

import GHC (moduleName, moduleNameString, moduleUnit)
import GHC.Unit.Module.Deps (Usage (..), dep_direct_mods)
import GHC.Unit.Module.ModIface (ModIface, mi_deps)
import GHC.Unit.Types (GenWithIsBoot (..), IsBootInterface (..), unitString)
import GHC.Utils.Fingerprint (Fingerprint)
import GHC.Utils.Panic (GhcException (ProgramError), throwGhcExceptionIO)

import Interface (abiHash, directDep, usageFile, usageLoadedModule, usages)
import Request

-- | Write a compiled module's ABI file and dep file, from its interface. The
-- ABI file has the interface's ABI hash. The dep file lists the usages GHC
-- recorded for its own recompilation check: the imported modules, as their
-- .abi files, and the files a splice loaded. See Note [Early cut-off by dep
-- files] in compile_per_module.bzl.
writeDepFiles :: Request -> ModIface -> IO ()
writeDepFiles r iface = do
  writeFile (reqAbi r) (show (abiHash iface :: Fingerprint) ++ "\n")
  cwd <- getCurrentDirectory
  -- A module that is only imported {-# SOURCE #-} is listed as its boot
  -- file's .abi-boot.
  let direct = [(gwib_mod d, gwib_isBoot d) | (_, d) <- map directDep (Set.toList (dep_direct_mods (mi_deps iface)))]
      bootSuffix m = if (m, IsBoot) `elem` direct && (m, NotBoot) `notElem` direct then "-boot" else ""
  -- Without usages, the dep file would say the module read nothing, and it
  -- would never compile again.
  us <- maybe (throwGhcExceptionIO (ProgramError (modName ++ ": its interface records no usages, so its dep file can't say what it read: don't compile it with -fno-write-if-self-recomp"))) pure (usages iface)
  -- Only the objects of the modules in this module's closure are inputs of
  -- the compile, so a splice can't use a module that it reaches only
  -- through a boot file (see Note [Template Haskell modules] in
  -- compile_per_module.bzl). GHC might still find such a module's object in
  -- the output directory, left by an earlier build, or the worker's session
  -- might already hold the module's code. So we fail the compile if a
  -- splice loaded such a module either way.
  outDir <- canonicalizePath (reqOutDir r)
  loaded <- fmap concat . forM us $ \u -> case usageFile u of
    Just path -> do
      ok <- doesFileExist path
      -- Only the directory is canonicalized. A profiled compile's .dyn_o
      -- files are links to the non-profiled compile's objects, so following
      -- the link would take the path out of the output directory.
      c <- if ok then (</> takeFileName path) <$> canonicalizePath (takeDirectory path) else pure path
      pure [map (\ch -> if ch == '/' then '.' else ch) (dropExtension (makeRelative outDir c)) | (outDir ++ "/") `isPrefixOf` c]
    Nothing -> pure [moduleNameString m | Just m <- [usageLoadedModule u]]
  let reached = [m | m <- loaded, m `notElem` reqLoadable r]
  unless (null reached) $
    throwGhcExceptionIO (ProgramError (modName ++ ": a splice ran code of " ++ unwords reached ++ ", which " ++ modName ++ " reaches only through hs-boot files, and per_module doesn't support that: build the target with compile_granularity = \"target\""))
  entries <- fmap concat . forM us $ \u -> case u of
    UsageHomeModule{usg_mod_name = m} -> homeAbi (moduleNameString m) (bootSuffix m)
    _ | Just m <- usageLoadedModule u -> homeAbi (moduleNameString m) ""
    -- Looked up by its unit as well as its name, since a module of another
    -- unit may have the same name.
    UsagePackageModule{usg_mod = m} ->
      let unit = unitString (moduleUnit m)
          name = moduleName m
       in case M.lookup (unit, moduleNameString name) (reqInterfaces r) of
            Just files -> pure [abiPath files]
            Nothing -> firstExisting (concat [[d </> modFile name <.> "abi", d </> modFile name <.> reqHisuf r] | d <- M.findWithDefault [] unit unitHidirs])
    _ | Just path <- usageFile u -> do
      -- Files outside the project (the libraries of GHC's own package db)
      -- aren't inputs of the action.
      ok <- doesFileExist path
      if ok then (\c -> [c | isUnder cwd c]) <$> canonicalizePath path else pure []
    _ -> pure []
  self <- if reqBoot r then pure [] else homeAbi modName "-boot"
  -- A prebuilt library's import directory is a link out of the project, so
  -- its interfaces are listed by their paths through the link, which are
  -- what the action's inputs name.
  let relPath p = do
        c <- canonicalizePath p
        pure (if isUnder cwd c then makeRelative cwd c else normalise p)
  rel <- mapM relPath (entries ++ self)
  writeFile (reqDepfile r) (unlines rel)
  where
    modName = map (\c -> if c == '/' then '.' else c) (reqModPath r)
    modFile = modulePath . moduleNameString
    modulePath = map (\c -> if c == '.' then '/' else c)
    homeAbi name suffix = case M.lookup (reqHomeUnit r, name ++ suffix) (reqInterfaces r) of
      Just files -> pure [abiPath files]
      Nothing -> filterM doesFileExist [reqHidir r </> modulePath name <.> ("abi" ++ suffix)]
    firstExisting paths = case paths of
      p : rest -> doesFileExist p >>= \ok -> if ok then pure [p] else firstExisting rest
      [] -> pure []
    -- A request can name hundreds of units, and a module can use modules
    -- of many of them.
    unitHidirs = M.fromListWith (flip (++)) [(unit, [d]) | (unit, d) <- reqUnitHidirs r]
    isUnder cwd p = (cwd ++ "/") `isPrefixOf` p

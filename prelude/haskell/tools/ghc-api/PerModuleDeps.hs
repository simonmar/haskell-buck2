{-# LANGUAGE CPP #-}
-- | The module graph of a target compiled per-module, from GHC's own
-- dependency analysis of its sources (see compile_per_module in
-- prelude/haskell/compile_per_module.bzl).
--
-- > per_module_deps --libdir=DIR OUT [--batch MODULES] NODE=SOURCE... -- GHC_FLAGS...
--
-- Each NODE=SOURCE is one of the target's nodes, as the rules name it, and
-- its source: a module, or a boot file as "Mod-boot". The GHC flags are the
-- target's, without the compiler: the analysis is this program's own, with
-- the GHC code that it is linked with, which is the same version as the GHC
-- that compiles the target. DIR is that GHC's libdir (see Libdir).
--
-- With --batch, MODULES lists the whole target's module names, one per
-- line. We use those names to resolve imports from other batches without
-- reading their sources.
--
-- OUT is a JSON object. "nodes" describes the home graph used to compile
-- this unit. When another unit imports a module from this one, it needs
-- the external graph. "external_groups" lists that graph's strongly
-- connected components in dependency order. If there are no boot files
-- the graphs agree and the list is empty.
--
-- Each entry in "nodes" has the following fields.
--
-- - "imports": the target's nodes that it depends on: its imports, and a
--   module's own boot file, which GHC checks the module against;
-- - "external": the modules it imports from other units, as [unit id,
--   module], where the unit is the one that defines the module;
-- - "th": whether it may run code at compile time: a splice, or an ANN
--   pragma, which GHC also evaluates with its interpreter;
-- - "th_reason", if "th" is true: why. "flags" if the target's flags turn
--   on TemplateHaskell or QuasiQuotes, "module" if the module's own pragmas
--   do, and "ann" if it has an ANN pragma (or something like one in a
--   comment);
-- - "cpp": whether it uses the C preprocessor;
-- - "programs": the programs that GHC runs for it and finds on PATH, by
--   name, such as a preprocessor that -F -pgmF names. A program may come
--   from the module's OPTIONS_GHC pragma or from the target's flags;
-- - "splice": the modules it imports at the splice level, if it has explicit
--   level imports (from GHC 9.14), as [unit id, module], with each unit that
--   the import comes through (see throughUnits). The member is absent if it
--   doesn't.
module Main (main) where

import Control.Monad (forM, unless, when)
import Control.Monad.IO.Class (liftIO)
import Data.Char (isSpace, ord, toLower)
import Data.Graph (flattenSCC, stronglyConnComp)
import Data.List (intercalate, isPrefixOf, isSuffixOf, nub, tails)
import qualified Data.Map as M
import Data.Maybe (isJust, mapMaybe, maybeToList)
import System.Environment (getArgs)
import System.Exit (ExitCode (..), exitWith)
import System.FilePath (normalise)
import System.IO (hPutStrLn, stderr)
import Text.Printf (printf)

import GHC
import GHC.Data.StringBuffer (StringBuffer (..), hGetStringBuffer, lexemeToString)
import GHC.Driver.Env (hsc_dflags, hsc_home_unit, hsc_units)
import GHC.Driver.Ppr (showSDoc)
import GHC.Driver.Session (defaultFatalMessager, defaultFlushOut, parseDynamicFilePragma, pgm_F, pgm_L, pgm_P, pgm_a, pgm_c, pgm_i, pgm_lc, pgm_lo, xopt)
import GHC.Iface.Errors (cannotFindModule)
import qualified GHC.LanguageExtensions as LangExt
import GHC.Unit.Finder (FindResult (..))
import GHC.Unit.Home (homeUnitId)
import GHC.Unit.Info (unitId)
import GHC.Unit.State (LookupResult (..), ModuleOrigin (..), lookupModuleWithSuggestions)
import GHC.Unit.Module.ModSummary (isBootSummary)
import GHC.Unit.Types (unitIdString, unitString)
#if MIN_VERSION_ghc(10,1,0)
import GHC.Unit.Types (ModuleLookupScope (LookupUser))
#endif
import GHC.Utils.Outputable (ppr)
#if MIN_VERSION_ghc(9,8,0)
import GHC.Driver.Config.Diagnostic (initIfaceMessageOpts)
import GHC.Iface.Errors.Ppr (missingInterfaceErrorDiagnostic)
#endif

import Pragmas (optionsPragmas)
import Imports (findImport, importLocated, importName, ordinaryImports, sourceImports, spliceImport, textualImports)
import Libdir (takeLibdir)
import Request (withoutRts)

main :: IO ()
main = do
  (libdir, args) <- takeLibdir "per_module_deps" =<< getArgs
  case break (== "--") args of
    (out : "--batch" : file : nodes, _ : flags) | Just sources <- mapM node nodes -> do
      modules <- lines <$> readFile file
      writeFile out =<< analyse libdir modules sources (withoutRts flags)
    (out : nodes, _ : flags) | Just sources <- mapM node nodes -> writeFile out =<< analyse libdir [] sources (withoutRts flags)
    _ -> hPutStrLn stderr "usage: per_module_deps --libdir=DIR OUT [--batch MODULES] NODE=SOURCE... -- GHC_FLAGS..." >> exitWith (ExitFailure 2)
  where
    node arg = case break (== '=') arg of
      (n, '=' : src) -> Just (n, src)
      _ -> Nothing

analyse :: FilePath -> [String] -> [(String, FilePath)] -> [String] -> IO String
analyse libdir modules sources flags = defaultErrorHandler defaultFatalMessager defaultFlushOut $ runGhc (Just libdir) $
  handleSourceError (\e -> printException e >> liftIO (exitWith (ExitFailure 1))) $ do
    dflags0 <- getSessionDynFlags
    logger <- getLogger
    (dflags, leftover, _) <- parseDynamicFlags logger dflags0 (map noLoc flags)
    unless (null leftover) . liftIO $ do
      hPutStrLn stderr ("per_module_deps: not GHC flags: " ++ unwords (map unLoc leftover))
      exitWith (ExitFailure 2)
    -- In GHC's mode for `ghc -M`, the finder takes a dependency's module to
    -- be in its package's only import directory without looking: in an
    -- early package db, the interface isn't there yet.
    _ <- setSessionDynFlags dflags{ghcMode = MkDepend}
    unit <- homeUnitId . hsc_home_unit <$> getSession
    -- The boot files aren't targets: GHC finds them next to their modules,
    -- from the {-# SOURCE #-} imports.
    setTargets =<< mapM (\(_, src) -> guessTarget src (Just unit) Nothing) [s | s@(_, src) <- sources, not ("-boot" `isSuffixOf` src)]
    -- Imports from other batches must not make GHC read those sources.
    let batch = not (null modules)
        targets = M.fromList sources
        other = M.fromList [(mkModuleName name, name) | name <- modules, M.notMember name targets]
    summaries <- mgModSummaries <$> depanal (M.keys other) False
    hsc <- getSession
    let byPath = M.fromList [(normalise src, n) | (n, src) <- sources]
    named <- liftIO . forM summaries $ \ms -> case ml_hs_file (ms_location ms) of
      Just src | Just n <- M.lookup (normalise src) byPath -> do
        -- Other batches rely on the names in srcs. An entry point such
        -- as Server.hs can be an implicit Main that nobody imports.
        let name = moduleNameString (ms_mod_name ms)
        when (batch && name /= n && name /= "Main") $ do
          hPutStrLn stderr ("per_module_deps: " ++ src ++ " declares module " ++ name ++ " but srcs names it " ++ n)
          exitWith (ExitFailure 1)
        pure (n, ms)
      _ -> do
        hPutStrLn stderr ("per_module_deps: GHC's dependency analysis found " ++ moduleNameString (ms_mod_name ms) ++ " in " ++ maybe "no file" id (ml_hs_file (ms_location ms)) ++ ", which isn't one of the target's sources")
        exitWith (ExitFailure 1)
    let isBoot ms = isBootSummary ms == IsBoot
        -- The node of each home module, and of its boot file.
        nodeOf = M.union other $ M.fromList [(ms_mod_name ms, n) | (n, ms) <- named, not (isBoot ms)]
        bootOf = M.fromList [(ms_mod_name ms, n) | (n, ms) <- named, isBoot ms]
        -- An import that names another package (PackageImports) isn't of a
        -- home module, even if a home module has the same name.
        home mn pkg = case pkg of
          OtherPkg _ -> Nothing
          _ -> M.lookup mn nodeOf
    nodes <- liftIO . forM named $ \(n, ms) -> do
      let imports = ordinaryImports ms
          opts = ms_hspp_opts ms
          own = [b | not (isBoot ms), Just b <- [M.lookup (ms_mod_name ms) bootOf]]
      external <- forM [i | i <- imports, let (mn, pkg) = importName i, home mn pkg == Nothing] $ \i -> do
        found <- findImport hsc i
        case found of
          Found _ m -> pure (unitString (moduleUnit m), moduleNameString (moduleName m))
          _ -> notFound hsc (importLocated i) found
      text <- maybe (readFile (ms_hspp_file ms)) (\b -> pure (lexemeToString b (len b))) (ms_hspp_buf ms)
      let splices f = xopt LangExt.TemplateHaskell f || xopt LangExt.QuasiQuotes f
          thReason
            | isBoot ms = Nothing
            | splices dflags = Just "flags"
            | splices opts = Just "module"
            | hasAnn text = Just "ann"
            | otherwise = Nothing
      -- The module's flags are read again from its original source, because
      -- the module's own flags (ms_hspp_opts) come from the preprocessed
      -- source. A preprocessor that -F -pgmF names usually writes a module
      -- without the pragma that named it, so those flags would leave it out.
      -- GHC reports any error in the pragmas when it compiles the module.
      sourceFlags <- maybe (pure dflags) (withSourcePragmas logger dflags) (ml_hs_file (ms_location ms))
      splice <-
        if not (isBoot ms) && explicitLevelImports opts
          then fmap (Just . concat) . forM [i | i <- textualImports ms, spliceImport i] $ \i -> do
            let (mn, pkg) = importName i
            case home mn pkg of
              Just _ -> pure [(unitIdString (homeUnitId (hsc_home_unit hsc)), moduleNameString mn)]
              Nothing -> do
                found <- findImport hsc i
                case found of
                  Found _ m -> pure [(u, moduleNameString mn) | u <- throughUnits hsc mn pkg m]
                  _ -> notFound hsc (importLocated i) found
          else pure Nothing
      pure
        ( n
        , nub (mapMaybe (uncurry home . importName) imports ++ mapMaybe (`M.lookup` bootOf) (sourceImports ms) ++ own)
        , external
        , thReason
        , xopt LangExt.Cpp opts || xopt LangExt.Cpp sourceFlags
        , pathPrograms dflags0 sourceFlags
        , splice
        )
    -- In the home graph each module depends on its boot file. In the
    -- external graph we add the reverse edge so that both belong to the
    -- same component and we keep the imports of both files. See Note
    -- [Compiling against dependencies module by module] in compile_per_module.bzl.
    let implementations = M.fromList [(boot, nodeOf M.! name) | (name, boot) <- M.toList bootOf]
        externalGroups
          | M.null bootOf = []
          | otherwise = map flattenSCC $ stronglyConnComp
              [(n, n, imports ++ maybeToList (M.lookup n implementations)) | (n, imports, _, _, _, _, _) <- nodes]
    pure (render externalGroups nodes)

-- | Fail as GHC does when it can't find an imported module, at the import.
notFound :: HscEnv -> Located ModuleName -> FindResult -> IO a
notFound hsc (L loc mn) found = do
  let dflags = hsc_dflags hsc
#if MIN_VERSION_ghc(9,8,0)
      doc = missingInterfaceErrorDiagnostic (initIfaceMessageOpts dflags) (cannotFindModule hsc mn found)
#else
      doc = cannotFindModule hsc mn found
#endif
  hPutStrLn stderr (showSDoc dflags (ppr loc) ++ ": error:\n" ++ unlines (map ("    " ++) (lines (showSDoc dflags doc))))
  exitWith (ExitFailure 1)

-- | The programs that GHC, compiling a module with the flags @opts@, finds
-- on PATH. Those are the programs which the flags name without a directory,
-- and which aren't the ones that GHC runs by default (@base@ has GHC's
-- defaults). For example, @-F -pgmF hspec-discover@ makes GHC run
-- hspec-discover from PATH. A toolchain names its programs with their
-- directories, so they don't count.
pathPrograms :: DynFlags -> DynFlags -> [String]
pathPrograms base opts = nub [p opts | p <- programs, p opts /= p base, '/' `notElem` p opts]
  where
    programs = [pgm_F, pgm_L, fst . pgm_P, pgm_c, fst . pgm_a, fst . pgm_lo, fst . pgm_lc, pgm_i]

-- | The flags, with those of the OPTIONS_GHC pragmas of the source file
-- added.
withSourcePragmas :: Logger -> DynFlags -> FilePath -> IO DynFlags
#if MIN_VERSION_ghc(9,14,0)
withSourcePragmas logger dflags src = do
  buf <- hGetStringBuffer src
  (flags, _, _) <- parseDynamicFilePragma logger dflags (optionsPragmas dflags buf src)
  pure flags
#else
withSourcePragmas _ dflags src = do
  buf <- hGetStringBuffer src
  (flags, _, _) <- parseDynamicFilePragma dflags (optionsPragmas dflags buf src)
  pure flags
#endif

-- | The units that an import of the module `m`, found in another unit, comes
-- through. Those are the units that re-export it (as a Cabal package's
-- reexported-modules does), and its own unit if that exposes it too. For a
-- module that nothing re-exports, that is just its own unit.
throughUnits :: HscEnv -> ModuleName -> PkgQual -> Module -> [String]
throughUnits hsc mn pkg m = case lookupImport (hsc_units hsc) mn pkg of
  LookupFound _ (_, origin)
    | not (null (fromExposedReexport origin)) ->
        map (unitIdString . unitId) (fromExposedReexport origin) ++ [own | fromOrigUnit origin == Just True]
  _ -> [own]
  where
    own = unitString (moduleUnit m)
#if MIN_VERSION_ghc(10,1,0)
    -- The import is one that the module's source has, so it may only name
    -- a module that the user can import.
    lookupImport units = lookupModuleWithSuggestions units LookupUser
#else
    lookupImport = lookupModuleWithSuggestions
#endif

-- | Whether a module has explicit level imports, so that the levels of its
-- imports say what its splices may run (see Note [Explicit level imports]
-- in compile_per_module.bzl). The test is whether implicit stage
-- persistence is off, rather than whether ExplicitLevelImports is on.
-- ExplicitLevelImports turns implicit stage persistence off, but a module
-- may turn it back on, and then its splices can still run code from its
-- ordinary imports.
explicitLevelImports :: DynFlags -> Bool
#if MIN_VERSION_ghc(9,14,0)
explicitLevelImports opts = not (xopt LangExt.ImplicitStagePersistence opts)
#else
explicitLevelImports _ = False
#endif

-- | Whether the (preprocessed) source has an ANN pragma, whose name, like
-- any pragma's, may be in any case.
hasAnn :: String -> Bool
hasAnn text = or [isAnn (dropWhile isSpace (drop 3 t)) | t <- tails text, "{-#" `isPrefixOf` t]
  where
    isAnn s = map toLower (take 3 s) == "ann" && all isSpace (take 1 (drop 3 s))

render :: [[String]] -> [(String, [String], [(String, String)], Maybe String, Bool, [String], Maybe [(String, String)])] -> String
render externalGroups nodes =
  "{\"external_groups\": " ++ list [list (map str group) | group <- externalGroups]
    ++ ",\n\"nodes\": {" ++ intercalate ",\n" (map node nodes) ++ "}}\n"
  where
    node (n, imports, external, thReason, cpp, programs, splice) =
      str n ++ ": {"
        ++ intercalate ", "
          ( ["\"imports\": " ++ list (map str imports), "\"external\": " ++ list [list [str u, str m] | (u, m) <- external], "\"th\": " ++ bool (isJust thReason)]
              ++ ["\"th_reason\": " ++ str r | Just r <- [thReason]]
              ++ ["\"cpp\": " ++ bool cpp]
              ++ ["\"programs\": " ++ list (map str programs)]
              ++ ["\"splice\": " ++ list [list [str u, str m] | (u, m) <- sp] | Just sp <- [splice]]
          )
        ++ "}"
    bool b = if b then "true" else "false"
    list xs = "[" ++ intercalate ", " xs ++ "]"
    str s = "\"" ++ concatMap char s ++ "\""
    char c
      | c == '"' || c == '\\' = ['\\', c]
      | ord c < 0x20 = printf "\\u%04x" (ord c)
      | otherwise = [c]

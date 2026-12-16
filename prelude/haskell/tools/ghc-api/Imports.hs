{-# LANGUAGE CPP #-}
-- | A module summary's imports, wherever each GHC version (9.6 to 10.1)
-- keeps them.
module Imports (Import, ordinaryImports, textualImports, sourceImports, importName, importLocated, spliceImport, findImport, findModuleByName) where

import GHC (GenLocated (..), Located, ModSummary, ModuleName, PkgQual (..), unLoc)
import GHC.Driver.Env (HscEnv)
import GHC.Unit.Finder (FindResult, findImportedModule)
import GHC.Unit.Module.ModSummary (ModSummary (ms_textual_imps), ms_imps, ms_srcimps)
#if MIN_VERSION_ghc(9,14,0)
import GHC.Types.Basic (ImportLevel (..))
#endif
#if MIN_VERSION_ghc(10,1,0)
import GHC.Unit.Finder (resolveImport, runFinderM)
import GHC.Types.UnresolvedImport (UnresolvedImport (..))
import GHC.Unit.Types (IsBootInterface (..), ModuleLookupScope (..))
#endif

-- | An import of a module summary. GHC 9.14 added an import level to each
-- import, which only spliceImport reads.
#if MIN_VERSION_ghc(10,1,0)
type Import = Located (UnresolvedImport PkgQual)
#elif MIN_VERSION_ghc(9,14,0)
type Import = (ImportLevel, PkgQual, Located ModuleName)
#else
type Import = (PkgQual, Located ModuleName)
#endif

-- | The module's imports that aren't {-# SOURCE #-} imports, including
-- those of its plugins.
ordinaryImports :: ModSummary -> [Import]

-- | The module's own imports that aren't {-# SOURCE #-} imports, without
-- those of its plugins.
textualImports :: ModSummary -> [Import]

-- | The module names of the module's {-# SOURCE #-} imports.
sourceImports :: ModSummary -> [ModuleName]

-- | An import's module name, and the package that it names (with
-- PackageImports), if any.
importName :: Import -> (ModuleName, PkgQual)

-- | An import's module name, with its source location.
importLocated :: Import -> Located ModuleName

-- | Whether an import is at the splice level (`import splice`). An import
-- before GHC 9.14, which added levels, never is.
spliceImport :: Import -> Bool

-- | Find the module that an import names, as GHC does when it compiles the
-- module. Since GHC 10.1, the lookup depends on where the import comes
-- from: GHC's implicit import of GHC.Essentials may name a hidden module,
-- for example.
findImport :: HscEnv -> Import -> IO FindResult

-- | Find a module by its name alone, as a user's import that names no
-- package would.
findModuleByName :: HscEnv -> ModuleName -> IO FindResult

#if MIN_VERSION_ghc(10,1,0)
-- Since GHC 10.1, ms_imps has the {-# SOURCE #-} imports too. Each import's
-- source location is kept outside its UnresolvedImport, and the finder's
-- lookups run in the finder's own monad.
ordinaryImports = filter ((== NotBoot) . ui_boot . unLoc) . ms_imps
textualImports = filter ((== NotBoot) . ui_boot . unLoc) . ms_textual_imps
sourceImports ms = [ui_mod_name (unLoc i) | i <- ms_srcimps ms]
importName (L _ i) = (ui_mod_name i, ui_pkg_qual i)
importLocated (L loc i) = L loc (ui_mod_name i)
spliceImport = (== SpliceLevel) . ui_level . unLoc
findImport hsc (L _ i) = runFinderM (resolveImport hsc i)
findModuleByName hsc mn = runFinderM (findImportedModule hsc LookupUser mn NoPkgQual)
#elif MIN_VERSION_ghc(9,14,0)
ordinaryImports = ms_imps
textualImports = ms_textual_imps
sourceImports ms = [mn | L _ mn <- ms_srcimps ms]
importName (_, pkg, L _ mn) = (mn, pkg)
importLocated (_, _, lmn) = lmn
spliceImport (level, _, _) = level == SpliceLevel
#else
ordinaryImports = ms_imps
textualImports = ms_textual_imps
sourceImports ms = [mn | (_, L _ mn) <- ms_srcimps ms]
importName (pkg, L _ mn) = (mn, pkg)
importLocated (_, lmn) = lmn
spliceImport _ = False
#endif

#if !MIN_VERSION_ghc(10,1,0)
findImport hsc i = let (mn, pkg) = importName i in findImportedModule hsc mn pkg
findModuleByName hsc mn = findImportedModule hsc mn NoPkgQual
#endif

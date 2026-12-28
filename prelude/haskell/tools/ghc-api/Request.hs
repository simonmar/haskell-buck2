-- | The request that the rules send to compile each module, and the flags
-- of the GHC session that compiles it.
module Request (Request (..), InterfacePaths (..), readRequest, withFinderRequest, interfaceEntries, lookupInterface, commandSessionArgs, moduleArg, outputDirFlags, sessionFlags, sessionFlagsWith, withRequestEnv, withoutRts) where

import Control.Exception (finally)
import Control.Monad (join)
import qualified Data.ByteString.Char8 as B8
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.List (isPrefixOf, isSuffixOf, stripPrefix)
import qualified Data.Map.Strict as M
import Data.Maybe (fromMaybe)
import System.FilePath (replaceFileName)

import GHC.Data.FastString (bytesFS, mkFastString, mkFastStringByteString, unpackFS)
import GHC.ResponseFile (expandResponse)

import Contract (contract)

-- | The request to compile one module, which the rules send as the
-- action's arguments (see Note [The persistent worker] in
-- compile_per_module.bzl):
--
-- > --request --contract V --target TARGET --libdir LIBDIR --depfile DEP --abi ABI
-- >   --diagnostics FILE --module Foo/Bar
-- >   --outdir OUT --hisuf SUF [--boot]
-- >   --hidir DIR [--unit-hidir=UNIT=DIR]... [--srcroot=SRCS]... [--module-list=FILE]
-- >   [--interface UNIT NODE HI ABI DYN_HI]... [--early-db UNIT DB]...
-- >   [--data-dir=VAR=DIR]... [--loadable=MODULE]...
-- >   -- ghc SESSION_FLAGS... -- -c Foo/Bar.hs -o ... -ohi ...
--
-- UNIT is the unit id, including for home modules. A boot file's NODE
-- ends in "-boot". In an --interface entry, ABI and DYN_HI are file
-- names in HI's directory. DYN_HI is "-" when there is no separate
-- dynamic interface.
--
-- Modules of the same target share a worker session when their session
-- flags agree. A module that runs a splice may need different package
-- flags. The worker takes the source after @-c@ and the output
-- flags from the module's arguments (@-o@, @-ohi@, @-dyno@, @-dynohi@,
-- @-hiedir@ and @-stubdir@).
-- The compile tool (PerModuleCompile) passes both sets of flags to GHC.
--
-- LIBDIR is the libdir of the GHC that compiles the module. The worker and
-- the compile tool run GHC's code in-process, and that code reads GHC's
-- settings and package database from the libdir.
data Request = Request
  { reqTarget :: String -- the target label and the way it is being built
  , reqLibdir :: FilePath
  , reqDepfile :: FilePath
  , reqAbi :: FilePath
  , reqDiagnostics :: FilePath -- where to write the compile's messages, such as warnings
  , reqModPath :: String -- Foo/Bar
  , reqSource :: FilePath
  , reqOutDir :: FilePath -- where GHC looks for objects to load into the interpreter
  , reqHisuf :: String
  , reqHidir :: FilePath -- where the worker searches for home modules missing from the map
  , reqUnitHidirs :: [(String, FilePath)] -- the dependencies' interface (and .abi) dirs, by unit id
  , reqHomeUnit :: String
  , reqInterfaces :: InterfaceMap
  , reqReload :: IO Request
  , reqEarlyDbs :: M.Map String FilePath
  , reqModuleList :: Maybe FilePath -- the names of the modules in a one-shot target
  , reqSrcRoots :: [FilePath] -- trees of the target's sources, which go on the session's import path
  , reqDataDirs :: [(String, FilePath)] -- the variables for the module's splices, with the data dirs they name (see Note [Data files of splices] in compile_per_module.bzl)
  , reqBoot :: Bool -- whether the module is a boot file
  , reqLoadable :: [String] -- for a module that runs Template Haskell, the target's modules whose objects the compile has, so that its splices may load them (see Note [Template Haskell modules] in compile_per_module.bzl)
  , reqCompiler :: String
  , reqSessionArgs :: [String] -- the flags shared by the modules in this session
  , reqModuleArgs :: [String] -- the module flags: `ghc -c`'s source and output files, -hiedir and -stubdir
  }

type InterfaceMap = M.Map (B8.ByteString, B8.ByteString) InterfacePaths

data InterfacePaths = InterfacePaths
  { interfacePath :: FilePath
  , abiPath :: FilePath
  , dynamicInterfacePath :: Maybe FilePath
  }

interfacePaths :: FilePath -> FilePath -> FilePath -> InterfacePaths
interfacePaths hi abi dynamic =
  InterfacePaths hi (replaceFileName hi abi) (if dynamic == "-" then Nothing else Just (replaceFileName hi dynamic))

-- | The value that the request's module flags give `flag`, such as the
-- interface file that @-ohi@ names.
moduleArg :: String -> Request -> Maybe FilePath
moduleArg flag r = flagArg flag (reqModuleArgs r)

flagArg :: String -> [String] -> Maybe String
flagArg flag args = case dropWhile (/= flag) args of
  _ : v : _ -> Just v
  _ -> Nothing

interfaceKey :: String -> String -> (B8.ByteString, B8.ByteString)
interfaceKey unit node = (bytesFS (mkFastString unit), bytesFS (mkFastString node))

lookupInterface :: Request -> String -> String -> Maybe InterfacePaths
lookupInterface r unit node = M.lookup (interfaceKey unit node) (reqInterfaces r)

interfaceEntries :: Request -> [(String, String, InterfacePaths)]
interfaceEntries r = [(decode unit, decode node, paths) | ((unit, node), paths) <- M.toList (reqInterfaces r)]
  where
    decode = unpackFS . mkFastStringByteString

-- | A lazy declaration can keep GHC's finder alive after a compile.
-- If each finder holds on to its request, the interface maps take
-- quadratic space in a chain of imports.
--
-- On a cache miss the finder runs the action in @current@ to get the
-- request. During compilation this just returns the original request.
-- When the compile finishes we replace the action with 'reqReload',
-- so the original map can be collected. The finder still checks its
-- cache first. Only a later cache miss makes it reread the response
-- file and rebuild the map.
withFinderRequest :: Request -> (IO Request -> IO a) -> IO a
withFinderRequest request compile = do
  current <- newIORef (pure request)
  compile (join (readIORef current)) `finally` (writeIORef current $! reqReload request)

-- | Buck writes one argument per line. Index the map by slices of the
-- file, so we only decode the paths that GHC needs. Let GHC handle
-- quoting, escapes and the file encoding for more complex arguments.
readRequest :: (FilePath -> IO [String]) -> [String] -> IO (Either String Request)
readRequest shared args = do
  (arguments, entries) <- mconcat <$> mapM expand args
  pure (parseRequest arguments (M.fromList entries) reload)
  where
    reload = readRequest shared args >>= either fail pure
    expand argument@('@' : file)
      | ".interfaces" `isSuffixOf` file = do
          contents <- B8.readFile file
          case rows (B8.lines contents) of
            Just entries | B8.all simple contents -> pure ([], entries)
            _ -> ordinary <$> expandResponse [argument]
      | otherwise = ordinary <$> shared file
    expand argument = pure (ordinary [argument])
    ordinary arguments = (arguments, [])
    simple c = c == '\n' || (c > ' ' && c < '\DEL' && c /= '\'' && c /= '"' && c /= '\\')
    rows (flag : unit : node : hi : abi : dyn : rest)
      | flag == B8.pack "--interface" =
          let paths = interfacePaths (B8.unpack hi) (B8.unpack abi) (B8.unpack dyn)
           in (((unit, node), paths) :) <$> rows rest
    rows [] = Just []
    rows _ = Nothing

-- | Parse the request from an action's command line. buck2 sends the whole
-- command line, so it starts with the program and the program's own
-- arguments. Those end at the "--request" marker, and are ignored.
parseRequest :: [String] -> InterfaceMap -> IO Request -> Either String Request
parseRequest args interfaces reload = case drop 1 (dropWhile (/= "--request") args) of
  "--contract" : v : rest
    | v == contract -> go empty rest
    | otherwise -> Left ("this program takes version " ++ contract ++ " of the rules' requests, but the rules sent version " ++ v ++ ": build it from the same version of the rules")
  _ -> Left "the request names no version: build this program from the same version of the rules"
  where
    go r ("--target" : v : rest) = go r{reqTarget = v} rest
    go r ("--libdir" : v : rest) = go r{reqLibdir = v} rest
    go r ("--depfile" : v : rest) = go r{reqDepfile = v} rest
    go r ("--abi" : v : rest) = go r{reqAbi = v} rest
    go r ("--diagnostics" : v : rest) = go r{reqDiagnostics = v} rest
    go r ("--module" : v : rest) = go r{reqModPath = v} rest
    go r ("--outdir" : v : rest) = go r{reqOutDir = v} rest
    go r ("--hidir" : v : rest) = go r{reqHidir = v} rest
    go r ("--hisuf" : v : rest) = go r{reqHisuf = v} rest
    go r ("--early-db" : unit : db : rest) = go r{reqEarlyDbs = M.insert unit db (reqEarlyDbs r)} rest
    go r ("--interface" : unit : node : hi : abi : dyn : rest) =
      let paths = interfacePaths hi abi dyn
       in go r{reqInterfaces = M.insert (interfaceKey unit node) paths (reqInterfaces r)} rest
    go r ("--boot" : rest) = go r{reqBoot = True} rest
    go r ("--" : compiler : rest)
      | null (reqTarget r) = Left "the request names no target (--target)"
      | null (reqLibdir r) = Left "the request names no libdir (--libdir)"
      | null (reqDiagnostics r) = Left "the request names no diagnostics file (--diagnostics)"
      | null (reqHidir r) = Left "the request names no interface directory (--hidir)"
      | otherwise =
          case break (== "--") rest of
            (session, "--" : moduleArgs@("-c" : source : _)) ->
              Right
                r
                  { reqCompiler = compiler
                  , reqSessionArgs = session
                  , reqHomeUnit = fromMaybe "main" (flagArg "-this-unit-id" session)
                  , reqModuleArgs = moduleArgs
                  , reqSource = source
                  , reqUnitHidirs = reverse (reqUnitHidirs r)
                  , reqSrcRoots = reverse (reqSrcRoots r)
                  , reqLoadable = reverse (reqLoadable r)
                  , reqDataDirs = reverse (reqDataDirs r)
                  }
            _ -> Left "expected -c followed by the source file in the module arguments"
    -- The repeated arguments are collected in reverse, and put in order
    -- above. There can be hundreds of them.
    go r (x : rest)
      | Just v <- stripPrefix "--unit-hidir=" x, (unit, '=' : d) <- break (== '=') v = go r{reqUnitHidirs = (unit, d) : reqUnitHidirs r} rest
      | Just v <- stripPrefix "--module-list=" x = go r{reqModuleList = Just v} rest
      | Just v <- stripPrefix "--srcroot=" x = go r{reqSrcRoots = v : reqSrcRoots r} rest
      | Just v <- stripPrefix "--loadable=" x = go r{reqLoadable = v : reqLoadable r} rest
      | Just v <- stripPrefix "--data-dir=" x, (var, '=' : d) <- break (== '=') v = go r{reqDataDirs = (var, d) : reqDataDirs r} rest
      | otherwise = Left ("unexpected request argument " ++ show x)
    go _ [] = Left "the request has no compiler command"
    empty =
      Request
        { reqTarget = ""
        , reqLibdir = ""
        , reqDepfile = ""
        , reqAbi = ""
        , reqDiagnostics = ""
        , reqModPath = ""
        , reqSource = ""
        , reqOutDir = ""
        , reqHisuf = ""
        , reqHidir = ""
        , reqUnitHidirs = []
        , reqHomeUnit = ""
        , reqInterfaces = interfaces
        , reqReload = reload
        , reqEarlyDbs = M.empty
        , reqModuleList = Nothing
        , reqSrcRoots = []
        , reqDataDirs = []
        , reqBoot = False
        , reqLoadable = []
        , reqCompiler = ""
        , reqSessionArgs = []
        , reqModuleArgs = []
        }

-- | The flags of the session that compiles the request's module. They are
-- the request's session flags, without two kinds of flag that only the ghc
-- program takes:
--
-- - options for the ghc program's runtime (@+RTS ... -RTS@), because the
--   worker has its own runtime;
-- - @-B@, which tells the ghc program its libdir. A toolchain whose GHC is
--   built from source passes it as part of the compiler command. The worker
--   takes the libdir from the request instead (@--libdir@).
--
-- The session also needs the interface directory and the target's
-- source trees. Each request supplies its own object directory so that
-- splices with different sets of inputs can share a session.
sessionFlags :: Request -> [String]
sessionFlags r = sessionFlagsWith (reqSessionArgs r) r

-- | 'sessionFlags', with the given arguments in place of the request's
-- session arguments.
sessionFlagsWith :: [String] -> Request -> [String]
sessionFlagsWith args r =
  filter (not . ("-B" `isPrefixOf`)) (withoutRts args)
    ++ ["-hidir", reqHidir r]
    ++ ["-i" ++ d | d <- reqSrcRoots r]

-- | The session arguments of a command line that 'parseRequest' would
-- parse, as they are on the command line. Where the command line names a
-- response file, the result names it too, unexpanded.
commandSessionArgs :: [String] -> [String]
commandSessionArgs args = takeWhile (/= "--") (drop 2 (dropWhile (/= "--") (drop 1 (dropWhile (/= "--request") args))))

-- | Where GHC looks for objects and interfaces of other home modules.
-- The request gives separate paths for the module being compiled.
outputDirFlags :: Request -> [String]
outputDirFlags r = ["-odir", reqOutDir r, "-hidir", reqHidir r]

-- | Add the variables of the request's data dirs to an environment, in place
-- of any variables with the same names. The request's splices need them.
withRequestEnv :: Request -> [(String, String)] -> [(String, String)]
withRequestEnv r env = vars ++ [(k, v) | (k, v) <- env, k `notElem` map fst vars]
  where
    vars = reqDataDirs r

-- | GHC's flags without options for its runtime (@+RTS ... -RTS@).
withoutRts :: [String] -> [String]
withoutRts args = case break (== "+RTS") args of
  (ghc, _ : rest) -> ghc ++ withoutRts (drop 1 (dropWhile (/= "-RTS") rest))
  (ghc, []) -> ghc

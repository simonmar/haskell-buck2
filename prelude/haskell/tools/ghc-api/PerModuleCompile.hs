-- | Compiles one module of a target compiled per-module with `ghc -c`, then
-- writes the module's .abi file and buck2 dep file from the interface GHC
-- wrote. It takes the same request as the persistent worker, and writes the
-- same files (see Request and DepFile, and compile_per_module in
-- prelude/haskell/compile_per_module.bzl).
--
-- It reads the interface with GHC's code, using the libdir that the request
-- names. This program must be built with the same version of GHC as the
-- GHC that compiles the module, because only that version can read the
-- module's interface.
module Main (main) where

import Control.Exception (SomeException, displayException, fromException, handle, throwIO)
import Control.Monad (forM_, unless, when)
import qualified Data.Map.Strict as M
import GHC.ResponseFile (expandResponse)
import qualified Data.ByteString as B
import System.Directory (createDirectoryIfMissing, createDirectoryLink, createFileLink, getTemporaryDirectory, makeAbsolute)
import System.Environment (getArgs, getEnvironment)
import System.Exit (ExitCode (..), exitWith)
import System.FilePath (takeDirectory, takeExtension, (</>))
import System.IO (Handle, IOMode (WriteMode), hPutStrLn, hSetBinaryMode, stderr, withBinaryFile)
import System.Process (CreateProcess (..), StdStream (..), createProcess, proc, waitForProcess)

import GHC.Utils.TmpFs (withTempDirectory)
import GHC.Utils.Panic (GhcException (..))

import DepFile (writeDepFiles)
import Interface (readInterface)
import Request

main :: IO ()
main = handle failed $ do
  -- The rules pass some of the request's arguments in response files (@file).
  parsed <- readRequest (\file -> expandResponse ['@' : file]) =<< getArgs
  r <- either (\err -> hPutStrLn stderr ("per_module_compile: " ++ err) >> exitWith (ExitFailure 2)) pure parsed
  mapM_ (createDirectoryIfMissing True) (moduleArg "-stubdir" r)
  -- GHC's interpreter runs the module's splices in GHC's own process, with
  -- GHC's environment. So GHC gets the variables of the request's data dirs
  -- (see Note [Data files of splices] in compile_per_module.bzl).
  env <- withRequestEnv r <$> getEnvironment
  tmp <- getTemporaryDirectory
  code <- withTempDirectory tmp "interfaces" $ \dir -> do
    flags <- interfaceFlags dir r
    (_, _, Just err, p) <- createProcess (proc (reqCompiler r) (flags ++ reqModuleArgs r)){std_err = CreatePipe, env = Just env}
    createDirectoryIfMissing True (takeDirectory (reqDiagnostics r))
    withBinaryFile (reqDiagnostics r) WriteMode (relay err)
    exitCode <$> waitForProcess p
  when (code /= 0) $ exitWith (ExitFailure code)
  case moduleArg "-ohi" r of
    Just hi -> readInterface (reqLibdir r) hi >>= writeDepFiles r
    Nothing -> hPutStrLn stderr "per_module_compile: the request names no interface file (-ohi)" >> exitWith (ExitFailure 2)

interfaceFlags :: FilePath -> Request -> IO [String]
interfaceFlags dir r = do
  -- Suppose we import A from the home unit and Lib.B from a package
  -- compiled per-module. We make these links in a temporary directory.
  --
  --   tmp/home/A.hi             -> .../A.hi
  --   tmp/1/db                  -> .../db-early-static
  --   tmp/1/interfaces/Lib/B.hi -> .../Lib/B.hi
  --
  -- We pass -hidir tmp/home and -package-db tmp/1/db to GHC. The early
  -- package db lists ${pkgroot}/interfaces as its import directory. GHC
  -- takes ${pkgroot} from the parent of the link, so it looks for Lib.B
  -- in tmp/1/interfaces. This lets each compile use its own tree without
  -- registering the package again.
  let home = dir </> "home"
      entries = interfaceEntries r
      units = M.fromList [(unit, db) | (unit, _, _) <- entries, Just db <- [M.lookup unit (reqEarlyDbs r)]]
      roots = M.fromList [(unit, dir </> show index) | (index, unit) <- zip [1 :: Int ..] (M.keys units)]
      databases = M.fromList [(db, roots M.! unit </> "db") | (unit, db) <- M.toList units]
      importDirs = M.insert (reqHomeUnit r) home (M.map (</> "interfaces") roots)
      redirect ("-package-db" : db : rest) = "-package-db" : M.findWithDefault db db databases : redirect rest
      redirect (arg : rest) = arg : redirect rest
      redirect [] = []
  forM_ (M.toList databases) $ \(db, link) -> do
    createDirectoryIfMissing True (takeDirectory link)
    makeAbsolute db >>= flip createDirectoryLink link
  forM_ entries $ \(unit, node, files) ->
    forM_ (M.lookup unit importDirs) $ \root -> do
      let name = takeWhile (/= '-') node
          link path = do
            let dest = root </> map (\c -> if c == '.' then '/' else c) name ++ takeExtension path
            createDirectoryIfMissing True (takeDirectory dest)
            makeAbsolute path >>= flip createFileLink dest
      link (interfacePath files)
      mapM_ link (dynamicInterfacePath files)
  pure (redirect (reqSessionArgs r) ++ outputDirFlags r{reqHidir = home})

-- | Copy GHC's diagnostics to stderr as they come, and to the request's
-- diagnostics file, bytes unchanged.
relay :: Handle -> Handle -> IO ()
relay h file = hSetBinaryMode h True >> hSetBinaryMode stderr True >> go
  where
    go = do
      chunk <- B.hGetSome h 65536
      unless (B.null chunk) (B.hPut stderr chunk >> B.hPut file chunk >> go)

-- | Fail with what went wrong, such as an interface that recorded no usages
-- (see DepFile), rather than with an uncaught exception.
failed :: SomeException -> IO ()
failed e = case fromException e of
  Just exit -> throwIO (exit :: ExitCode)
  Nothing -> do
    hPutStrLn stderr ("per_module_compile: " ++ case fromException e of
      Just (ProgramError m) -> m
      _ -> displayException e)
    exitWith (ExitFailure 1)

-- | A process's exit code, as a shell gives it: 128 plus the signal's number
-- for a process killed by a signal.
exitCode :: ExitCode -> Int
exitCode ExitSuccess = 0
exitCode (ExitFailure n) = if n < 0 then 128 - n else n

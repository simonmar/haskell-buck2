-- A stand-in for a package's SetupHooks.hs, which runs a pre-build rule as
-- the runPreBuildRule hook of a real hooks executable does. It reads the
-- rule's command from the file descriptor that its first argument names, and
-- runs it in the current directory, which is laid out like the package. Its
-- commands are the names of the rules, where a real hooks executable's are
-- encoded by Cabal.
module SetupHooks (setupHooks) where

import GHC.IO.Handle.FD (fdToHandle)
import System.Environment (getArgs)
import System.IO (hGetContents)
import System.Process (callProcess)

setupHooks :: IO ()
setupHooks = do
  args <- getArgs
  case args of
    [input, _output, "runPreBuildRule"] -> do
      command <- hGetContents =<< fdToHandle (read input)
      case words command of
        ["gen"] -> callProcess "gentool" ["Gen", "defs.txt", "dist/build/autogen/Gen.hs"]
        ["count"] -> do
          n <- length . lines <$> readFile "dist/build/autogen/Gen.hs"
          writeFile "dist/build/autogen/Count.hs" ("module Count where\ngenLines :: Int\ngenLines = " ++ show n ++ "\n")
        ["cgen"] -> do
          writeFile "dist/build/autogen/Num.h" "#define NUM 5\n"
          writeFile "dist/build/autogen/num.c" "#include \"Num.h\"\nint num(void) { return NUM; }\n"
          writeFile "dist/build/include/hooked.h" "#define HOOKED 100\n"
        _ -> fail ("unknown command: " ++ command)
    _ -> fail ("unexpected arguments: " ++ unwords args)

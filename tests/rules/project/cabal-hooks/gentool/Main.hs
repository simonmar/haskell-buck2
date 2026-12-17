-- Turns lines of "name value" into a Haskell module of Int definitions. The
-- lines come from the input file and from the file extra.txt among the
-- package's data-files, which the tool finds through cabal_hooks_datadir.
module Main (main) where

import System.Environment (getArgs, getEnv)

main :: IO ()
main = do
  [modName, input, output] <- getArgs
  dataDir <- getEnv "cabal_hooks_datadir"
  defs <- map words . lines <$> ((++) <$> readFile input <*> readFile (dataDir ++ "/extra.txt"))
  writeFile output $
    unlines $
      ("module " ++ modName ++ " where")
        : concat [[name ++ " :: Int", name ++ " = " ++ value] | [name, value] <- defs]

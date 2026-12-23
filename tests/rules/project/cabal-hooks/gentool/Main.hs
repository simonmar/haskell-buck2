-- Turns lines of "name value" into a Haskell module of Int definitions.
module Main (main) where

import System.Environment (getArgs)

main :: IO ()
main = do
  [modName, input, output] <- getArgs
  defs <- map words . lines <$> readFile input
  writeFile output $
    unlines $
      ("module " ++ modName ++ " where")
        : concat [[name ++ " :: Int", name ++ " = " ++ value] | [name, value] <- defs]

module Main (main) where

import P.Use (use)

foreign import ccall "cs_value" csValue :: Int

main :: IO ()
main = print (use, csValue)

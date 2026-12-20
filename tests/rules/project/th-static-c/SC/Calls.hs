{-# LANGUAGE TemplateHaskell #-}
module SC.Calls (five) where

import Language.Haskell.TH (integerL, litE)
import SC.Lib (csValue)

five :: Int
five = $(litE (integerL (fromIntegral csValue)))

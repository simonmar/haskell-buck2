{-# LANGUAGE TemplateHaskell #-}
module F.Other (other) where

import Language.Haskell.TH.Syntax (lift)

other :: Int
other = $(lift (1 :: Int))

{-# LANGUAGE ExplicitLevelImports, TemplateHaskell #-}
module EP.Th (th) where

import splice Language.Haskell.TH (integerL, litE)

th :: Int
th = $(litE (integerL 1))

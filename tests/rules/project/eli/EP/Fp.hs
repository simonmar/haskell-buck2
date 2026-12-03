{-# LANGUAGE ExplicitLevelImports, TemplateHaskell #-}
module EP.Fp (fp) where

import splice Language.Haskell.TH (litE, stringL)
import splice System.FilePath (takeExtension)

fp :: String
fp = $(litE (stringL (takeExtension "a.hs")))

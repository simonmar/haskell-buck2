{-# LANGUAGE ForeignFunctionInterface #-}

module Hooked (total) where

import Count
import Gen

foreign import ccall "num" num :: Int

total :: Int
total = answer + seven + genLines + num

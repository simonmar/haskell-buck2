{-# LANGUAGE CPP #-}

module Main (main) where

#include "hooked.h"

import Hooked (total)

main :: IO ()
main = print (total + HOOKED)

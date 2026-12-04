{-# LANGUAGE CPP #-}
module Fragment (fragment) where

fragment :: String
fragment =
#include "fragment.txt"

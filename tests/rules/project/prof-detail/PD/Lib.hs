module PD.Lib (work) where

-- NOINLINE keeps work a function of its own after optimisation, so that a
-- cost centre for it is in the profile.
{-# NOINLINE work #-}
work :: Int -> Int
work n = sum [1 .. n]

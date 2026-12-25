module FR.Lib (frValue) where

foreign import ccall "fr_value" frValue :: Int

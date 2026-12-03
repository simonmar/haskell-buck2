{-# LANGUAGE TemplateHaskell #-}
module F.Embed (msg) where

import Language.Haskell.TH.Syntax (addDependentFile, lift, runIO)

msg :: String
msg = $(do
  let file = "th-files/msg.txt"
  addDependentFile file
  text <- runIO (readFile file)
  lift (filter (/= '\n') text))

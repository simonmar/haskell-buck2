module P.Through (shell') where

import System.Process (CreateProcess, shell)

shell' :: String -> CreateProcess
shell' = shell

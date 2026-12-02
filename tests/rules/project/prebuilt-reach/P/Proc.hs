module P.Proc (shell') where

import System.Process (CreateProcess, shell)

shell' :: String -> CreateProcess
shell' = shell

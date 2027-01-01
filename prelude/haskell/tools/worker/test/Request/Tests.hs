module Request.Tests (tests) where

import Control.Exception (bracket)
import System.Directory (getTemporaryDirectory, removeFile)
import System.IO (hClose, hPutStr, openTempFile)

import Test.Tasty
import Test.Tasty.HUnit

import Contract (contract)
import Request

tests :: TestTree
tests = testGroup "interface maps"
  [ testCase "the unit and boot suffix distinguish entries" $ do
      let row unit node path = ["--interface", unit, node, path, path ++ ".abi", "-"]
      readMap (row "a" "M" "first" ++ row "b" "M" "second" ++ row "a" "M-boot" "boot") $ \request -> do
        interfacePath <$> lookupInterface request "b" "M" @?= Just "second"
        abiPath <$> lookupInterface request "a" "M-boot" @?= Just "boot.abi"
        interfacePath <$> lookupInterface request "a" "M" @?= Just "first"
  , testCase "the ABI and dynamic interface share the interface directory" $
      readMap ["--interface", "a", "M-boot", "out/M.hi-boot", "M.abi-boot", "M.dyn_hi-boot"] $ \request -> do
        abiPath <$> lookupInterface request "a" "M-boot" @?= Just "out/M.abi-boot"
        (lookupInterface request "a" "M-boot" >>= dynamicInterfacePath) @?= Just "out/M.dyn_hi-boot"
  , testCase "GHC decodes quoted paths" $
      readMap ["--interface", "a", "M", "\"a dir/M.hi\"", "M.abi", "M.dyn_hi"] $ \request -> do
        interfacePath <$> lookupInterface request "a" "M" @?= Just "a dir/M.hi"
        abiPath <$> lookupInterface request "a" "M" @?= Just "a dir/M.abi"
        (lookupInterface request "a" "M" >>= dynamicInterfacePath) @?= Just "a dir/M.dyn_hi"
  , testCase "only a lookup after the compile rereads the map" $
      readMap ["--interface", "a", "M", "M.hi", "M.abi", "-"] $ \request -> do
        let path current = interfacePath <$> lookupInterface current "a" "M"
        late <- withFinderRequest request{reqInterfaces = mempty} $ \getRequest -> do
          getRequest >>= \current -> path current @?= Nothing
          pure getRequest
        late >>= \current -> path current @?= Just "M.hi"
  ]

readMap :: [String] -> (Request -> Assertion) -> Assertion
readMap entries check = do
  directory <- getTemporaryDirectory
  bracket (openTempFile directory "test.interfaces") (removeFile . fst) $ \(file, handle) -> do
    hPutStr handle (unlines entries)
    hClose handle
    let arguments = ["--request", "--contract", contract, "--target", "test", "--libdir", "lib", "--diagnostics", "diag",
                     "--hidir", "out", '@' : file, "--", "ghc", "--", "-c", "Test.hs"]
    result <- readRequest (const (assertFailure "unexpected shared response file")) arguments
    either assertFailure check result

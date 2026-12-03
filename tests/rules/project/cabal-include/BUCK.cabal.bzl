# A build spec as `cabal buck2` would write it for a library whose module
# #includes a file from its include-dirs that isn't a C header.

load("//buck2:cabal.bzl", "cabal_targets")

local_build_spec = {
    "cabal_buck2": "0.7.0.0",
    "package": {"name": "cabal-include", "version": "0.1.0.0"},
    "components": [
        {
            "kind": "library",
            "name": "cabal-include",
            "srcs": {"Fragment": "src/Fragment.hs"},
            "language": "Haskell2010",
            "include_dirs": ["include"],
            "deps": [{"package": "base"}],
        },
    ],
}

def generated_targets(**kwargs):
    cabal_targets(local_build_spec, **kwargs)

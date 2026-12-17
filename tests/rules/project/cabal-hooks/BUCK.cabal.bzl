# A build spec as `cabal buck2` would write it for a package with
# build-type: Hooks, whose two pre-build rules generate modules of its
# library. The rule gen runs the build tool gentool on defs.txt, and gentool
# reads one of the package's data-files too. The rule count reads gen's
# output.
#
# The hooks executable is a stand-in (SetupHooks.hs), so that the test needs
# neither Cabal nor Cabal-hooks.

load("//buck2:cabal.bzl", "cabal_targets")

local_build_spec = {
    "cabal_buck2": "0.7.0.0",
    "package": {"name": "cabal-hooks", "version": "0.1.0.0"},
    "components": [
        {
            "kind": "library",
            "name": "cabal-hooks",
            "srcs": {
                "Hooked": "src/Hooked.hs",
                "Gen": {"hook_rule": "lib-rule-gen", "output": "dist/build/autogen/Gen.hs"},
                "Count": {"hook_rule": "lib-rule-count", "output": "dist/build/autogen/Count.hs"},
            },
            "language": "Haskell2010",
            "deps": [{"package": "base"}],
            "build_tools": [{"exe": "gentool", "package": "cabal-hooks"}],
            "hook_rules": [
                {
                    "name": "lib-rule-count",
                    "command": "lib-rule-count-command",
                    "inputs": [{"rule": "lib-rule-gen", "output": "dist/build/autogen/Gen.hs"}],
                    "outputs": ["dist/build/autogen/Count.hs"],
                },
                {
                    "name": "lib-rule-gen",
                    "command": "lib-rule-gen-command",
                    "inputs": [{"src": "defs.txt"}],
                    "outputs": ["dist/build/autogen/Gen.hs"],
                },
            ],
        },
        {
            "kind": "executable",
            "name": "gentool",
            "main_is": "gentool/Main.hs",
            "language": "Haskell2010",
            "deps": [{"package": "base"}],
        },
        {
            "kind": "executable",
            "name": "cabal-hooks-total",
            "main_is": "app/Main.hs",
            "language": "Haskell2010",
            "deps": [{"package": "base"}, {"package": "cabal-hooks"}],
        },
    ],
    "data": {"dir": "data", "files": ["*.txt"]},
    "setup_hooks": {"main": "setup-hooks-main", "packages": ["base", "process"]},
}

def generated_targets(**kwargs):
    cabal_targets(local_build_spec, **kwargs)

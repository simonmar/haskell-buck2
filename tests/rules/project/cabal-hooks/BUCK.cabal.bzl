# A build spec as `cabal buck2` would write it for a package with
# build-type: Hooks, whose pre-build rules generate sources of its library.
# The rule gen runs the build tool gentool on defs.txt, and gentool reads one
# of the package's data-files too. The rule count reads gen's output. Both
# generate modules. The rule cgen generates a C source, a header that the C
# source includes, and the header that the library installs, which the
# executable includes.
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
            "c_sources": [{"hook_rule": "lib-rule-cgen", "output": "dist/build/autogen/num.c"}],
            "include_dirs": ["include"],
            "install_includes": [
                {"path": "hooked.h", "src": {"hook_rule": "lib-rule-cgen", "output": "dist/build/include/hooked.h"}},
            ],
            "hook_rules": [
                {
                    "name": "lib-rule-cgen",
                    "command": "lib-rule-cgen-command",
                    "inputs": [],
                    "outputs": ["dist/build/autogen/Num.h", "dist/build/autogen/num.c", "dist/build/include/hooked.h"],
                },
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
            "hook_rule_includes": {
                "Num.h": {"hook_rule": "lib-rule-cgen", "output": "dist/build/autogen/Num.h"},
                "hooked.h": {"hook_rule": "lib-rule-cgen", "output": "dist/build/include/hooked.h"},
            },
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

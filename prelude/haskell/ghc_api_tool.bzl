# The packages the tools use, all of which come with GHC.
GHC_API_TOOL_PACKAGES = ["base", "bytestring", "containers", "directory", "filepath", "ghc", "ghc-boot", "process"]

# The tools of the per-module compiles, by the name of their Main module. The
# tools' sources are in prelude//haskell/tools/ghc-api, and each source is
# also a target of prelude//haskell/tools, named after its path there.
GHC_API_TOOLS = {
    "per_module_compile": "PerModuleCompile",
    "per_module_deps": "PerModuleDeps",
}

def _src(module):
    return "prelude//haskell/tools:ghc-api/{}.hs".format(module)

# The worker shares these modules with both command-line tools.
GHC_API_SHARED_SRCS = {m: _src(m) for m in ["Contract", "DepFile", "Imports", "Interface", "Pragmas", "Request"]}
_TOOL_SRCS = GHC_API_SHARED_SRCS | {"Libdir": _src("Libdir")}

def ghc_api_tool_srcs(tool: str) -> dict[str, str]:
    """The `srcs` of a haskell_binary() that builds one of GHC_API_TOOLS,
    keyed by module name.

    The default tools link against the compiler's installed ghc package.
    A toolchain that builds GHC from source can build these tools against
    its own GHC library and pass them in `per_module_deps` and
    `per_module_compile`.
    """
    return _TOOL_SRCS | {"Main": _src(GHC_API_TOOLS[tool])}

def ghc_api_tool_sources() -> list[str]:
    """The tools' source files, relative to prelude//haskell/tools."""
    return ["ghc-api/{}.hs".format(module) for module in _TOOL_SRCS.keys() + GHC_API_TOOLS.values()]

def check_ghc_api_tool_sources(found: list[str]):
    """Fails if a source in `found` isn't one of ghc_api_tool_sources().

    The modules are listed here, rather than found with a glob, because a
    toolchain in another cell can't glob the tools' directory. So the
    directory's BUCK file passes its own glob here, to make sure that a new
    module doesn't go unlisted.
    """
    missing = [src for src in found if src not in ghc_api_tool_sources()]
    if missing:
        fail("add these modules to ghc_api_tool.bzl: " + ", ".join(missing))

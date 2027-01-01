load("@prelude//haskell:toolchain.bzl", "HaskellPlatformInfo", "HaskellToolchainInfo", "print_libdir")
load("@prelude//toolchains:haskell.bzl", "haskell_toolchain_with_tools")

def _tool(tool):
    if isinstance(tool, Dependency):
        return tool[RunInfo]
    return tool

def _haskell_toolchain_impl(ctx):
    if ctx.attrs.profiled_shared and _version_tuple(ctx.attrs.ghc_version) < (9, 12):
        fail("profiled_shared needs GHC 9.12 or later, but the toolchain's GHC is {}".format(ctx.attrs.ghc_version))
    compiler = _tool(ctx.attrs.compiler)
    return [
        DefaultInfo(),
        HaskellToolchainInfo(
            compile_granularity = ctx.attrs.compile_granularity,
            compiler = compiler,
            packager = _tool(ctx.attrs.packager),
            linker = compiler,
            haddock = _tool(ctx.attrs.haddock),
            hsc2hs = _tool(ctx.attrs.hsc2hs),
            compiler_flags = ctx.attrs.compiler_flags,
            linker_flags = ctx.attrs.linker_flags,
            compile_env = ctx.attrs.compile_env,
            link_env = ctx.attrs.link_env,
            dynamic_ghc = ctx.attrs.dynamic_ghc,
            profiled_shared = ctx.attrs.profiled_shared,
            ghc_version = ctx.attrs.ghc_version,
            libdir = print_libdir(ctx.actions, "libdir", compiler, ctx.attrs.compile_env),
        ),
        HaskellPlatformInfo(name = host_info().arch),
    ]

# The major and minor numbers of a GHC version, such as (9, 12) for "9.12.2".
def _version_tuple(version: str) -> (int, int):
    parts = version.split(".")
    return (int(parts[0]), int(parts[1]))

# A tool is either the name of a program on $PATH, or a target that builds it.
def _tool_attr(default):
    return attrs.one_of(attrs.exec_dep(providers = [RunInfo]), attrs.string(), default = default)

haskell_bootstrap_toolchain = rule(
    impl = _haskell_toolchain_impl,
    attrs = {
        "compiler": _tool_attr("ghc"),
        "packager": _tool_attr("ghc-pkg"),
        "haddock": _tool_attr("haddock"),
        "hsc2hs": _tool_attr("hsc2hs"),
        "compiler_flags": attrs.list(attrs.string(), default = []),
        "linker_flags": attrs.list(attrs.string(), default = []),
        "compile_env": attrs.dict(attrs.string(), attrs.string(), default = {}),
        "link_env": attrs.dict(attrs.string(), attrs.string(), default = {}),
        # Whether the `compiler` above is itself dynamically linked.
        # We need to know this because it affects how Template Haskell
        # code needs to be compiled. It can be found by running `ghc
        # --info`: look for the "GHC Dynamic" value.
        "dynamic_ghc": attrs.bool(default = True),
        # See HaskellToolchainInfo. `[haskell] profiled_shared` in the
        # buckconfig sets the default.
        "profiled_shared": attrs.bool(default = read_root_config("haskell", "profiled_shared", "false").lower() == "true"),
        # The version of the `compiler` above, as `ghc --numeric-version`
        # prints it (see HaskellToolchainInfo).
        "ghc_version": attrs.string(),
        # See HaskellToolchainInfo.
        "compile_granularity": attrs.enum(["target", "module"], default = "target"),
    },
    is_toolchain_rule = True,
)

def haskell_toolchain(
        name,
        dynamic_ghc = True,
        per_module_worker = "builtin",
        *,
        per_module_deps = None,
        per_module_compile = None,
        per_module_worker_program = None,
        per_module_worker_rts_options = None,
        per_module_worker_sessions = None,
        per_module_worker_session_mode = None,
        visibility = None,
        **compiler_attrs):
    """Declare a bootstrap compiler and the full toolchain that uses it.

    Projects with their own bootstrap compiler can call
    `haskell_toolchain_with_tools` directly.
    """
    bootstrap = name + "-bootstrap"
    haskell_bootstrap_toolchain(name = bootstrap, dynamic_ghc = dynamic_ghc, visibility = visibility, **compiler_attrs)
    haskell_toolchain_with_tools(
        name = name,
        bootstrap = ":" + bootstrap,
        dynamic_ghc = dynamic_ghc,
        per_module_deps = per_module_deps,
        per_module_compile = per_module_compile,
        per_module_worker = per_module_worker,
        per_module_worker_program = per_module_worker_program,
        per_module_worker_rts_options = per_module_worker_rts_options,
        per_module_worker_sessions = per_module_worker_sessions,
        per_module_worker_session_mode = per_module_worker_session_mode,
        visibility = visibility,
    )

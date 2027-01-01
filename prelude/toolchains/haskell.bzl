# Copyright (c) Meta Platforms, Inc. and affiliates.
#
# This source code is dual-licensed under either the MIT license found in the
# LICENSE-MIT file in the root directory of this source tree or the Apache
# License, Version 2.0 found in the LICENSE-APACHE file in the root directory
# of this source tree. You may select, at your option, one of the
# above-listed licenses.

load("@prelude//:prelude.bzl", "native")
load("@prelude//haskell:ghc_api_tool.bzl", "GHC_API_TOOL_PACKAGES", "ghc_api_tool_srcs")
load(
    "@prelude//haskell:per_module_worker.bzl",
    "PER_MODULE_WORKER_PACKAGES",
    "per_module_worker_link_flags",
    "per_module_worker_rts_options",
    "per_module_worker_session_mode",
    "per_module_worker_sessions",
    "per_module_worker_srcs",
)
load("@prelude//haskell:toolchain.bzl", "HaskellPlatformInfo", "HaskellToolchainInfo", "HaskellTools", "per_module_worker_info", "print_libdir")

def _system_haskell_toolchain_impl(ctx: AnalysisContext) -> list[Provider]:
    return [
        DefaultInfo(),
        HaskellToolchainInfo(
            compiler = ctx.attrs.compiler,
            packager = ctx.attrs.packager,
            linker = ctx.attrs.compiler,
            libdir = print_libdir(ctx.actions, "libdir", ctx.attrs.compiler, {}),
            haddock = "haddock",
            compiler_flags = [],
            linker_flags = [],
            ghc_version = ctx.attrs.ghc_version,
        ),
        HaskellPlatformInfo(
            name = host_info().arch,
        ),
    ]

_system_haskell_toolchain = rule(
    impl = _system_haskell_toolchain_impl,
    attrs = {
        "compiler": attrs.string(default = "ghc"),
        "packager": attrs.string(default = "ghc-pkg"),
        # The version of `compiler`, as `ghc --numeric-version` prints it.
        "ghc_version": attrs.string(),
    },
    is_toolchain_rule = True,
)

def system_haskell_toolchain(name, **kwargs):
    bootstrap = name + "-bootstrap"
    _system_haskell_toolchain(name = bootstrap, **kwargs)
    haskell_toolchain_with_tools(name = name, bootstrap = ":" + bootstrap, visibility = kwargs.get("visibility"))

def _haskell_toolchain_with_tools_impl(ctx: AnalysisContext) -> list[Provider]:
    worker = None
    if ctx.attrs.per_module_worker_program:
        # Buck starts a process for each WorkerInfo, so all targets in this
        # configuration must share this one.
        worker = per_module_worker_info(
            ctx.attrs.per_module_worker_program[RunInfo],
            ctx.attrs.bootstrap[HaskellToolchainInfo].compile_env,
            ctx.attrs.per_module_worker_rts_options,
            int(ctx.attrs.per_module_worker_sessions) if ctx.attrs.per_module_worker_sessions else None,
            ctx.attrs.per_module_worker_session_mode or None,
        )
    return [
        DefaultInfo(),
        ctx.attrs.bootstrap[HaskellToolchainInfo],
        ctx.attrs.bootstrap[HaskellPlatformInfo],
        HaskellTools(
            per_module_deps = ctx.attrs.per_module_deps[RunInfo],
            per_module_compile = ctx.attrs.per_module_compile[RunInfo],
            per_module_worker = worker,
        ),
    ]

_haskell_toolchain_with_tools = rule(
    impl = _haskell_toolchain_with_tools_impl,
    attrs = {
        # A toolchain dependency preserves the target configuration and uses the
        # consuming target's execution platform. With attrs.dep, Buck could build
        # the tools for a different platform. With attrs.exec_dep, two configurations
        # of the same target could share a worker and mix incompatible interfaces.
        # See Note [What the worker can share] in prelude/haskell/compile_per_module.bzl.
        "bootstrap": attrs.toolchain_dep(providers = [HaskellToolchainInfo, HaskellPlatformInfo]),
        "per_module_deps": attrs.exec_dep(providers = [RunInfo]),
        "per_module_compile": attrs.exec_dep(providers = [RunInfo]),
        "per_module_worker_program": attrs.option(attrs.exec_dep(providers = [RunInfo]), default = None),
        "per_module_worker_rts_options": attrs.list(attrs.string(), default = per_module_worker_rts_options()),
        # An empty string means that the worker uses its own default, since
        # `attrs.option` can't default to a value.
        "per_module_worker_sessions": attrs.string(default = per_module_worker_sessions()),
        "per_module_worker_session_mode": attrs.string(default = per_module_worker_session_mode()),
    },
    is_toolchain_rule = True,
)

def _tool_binary(bootstrap, name, srcs, packages = GHC_API_TOOL_PACKAGES, link_style = "static", linker_flags = []):
    """Build a tool against GHC's installed packages and return its target."""
    # A project's package targets may provide different versions or omit
    # the ghc package altogether.
    flags = [arg for p in packages for arg in ["-package", p]]
    native.haskell_binary(
        name = name,
        srcs = srcs,
        _haskell_toolchain = bootstrap,
        compiler_flags = ["-O"] + flags,
        # Debug information from the ghc library can make each tool a gigabyte.
        linker_flags = ["-optl-Wl,-S"] + flags + linker_flags,
        link_style = link_style,
    )
    return ":" + name

def haskell_toolchain_with_tools(
        name,
        bootstrap,
        dynamic_ghc = True,
        per_module_deps = None,
        per_module_compile = None,
        per_module_worker = "none",
        per_module_worker_program = None,
        **kwargs):
    """Add the tools built with `bootstrap` to create the full Haskell toolchain.

    Buck resolves toolchain dependencies before deciding how to compile.
    To avoid a cycle, set `_haskell_toolchain = "toolchains//:haskell-bootstrap"`
    on custom tools and the Haskell libraries they build from source.
    """
    if per_module_deps == None:
        per_module_deps = _tool_binary(bootstrap, name + "-per-module-deps", ghc_api_tool_srcs("per_module_deps"))
    if per_module_compile == None:
        per_module_compile = _tool_binary(bootstrap, name + "-per-module-compile", ghc_api_tool_srcs("per_module_compile"))

    if per_module_worker != "none" and per_module_worker_program == None:
        per_module_worker_program = _tool_binary(
            bootstrap,
            name + "-worker",
            per_module_worker_srcs(),
            packages = PER_MODULE_WORKER_PACKAGES,
            linker_flags = per_module_worker_link_flags(),
            link_style = select_map(dynamic_ghc, lambda dynamic: "shared" if dynamic else "static"),
        )

    def worker_program(mode):
        if mode == "none":
            return None
        if mode == "builtin":
            return per_module_worker_program
        fail("per_module_worker must be 'builtin' or 'none', got {}".format(mode))

    _haskell_toolchain_with_tools(
        name = name,
        bootstrap = bootstrap,
        per_module_deps = per_module_deps,
        per_module_compile = per_module_compile,
        per_module_worker_program = select_map(per_module_worker, worker_program),
        **kwargs
    )

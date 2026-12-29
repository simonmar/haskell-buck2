# Copyright (c) Meta Platforms, Inc. and affiliates.
#
# This source code is dual-licensed under either the MIT license found in the
# LICENSE-MIT file in the root directory of this source tree or the Apache
# License, Version 2.0 found in the LICENSE-APACHE file in the root directory
# of this source tree. You may select, at your option, one of the
# above-listed licenses.

load("@prelude//:prelude_rule.bzl", "prelude_rule")
load("@prelude//decls:common.bzl", "buck")
load("@prelude//decls:toolchains_common.bzl", "toolchains_common")
load("@prelude//haskell:compile.bzl", "CompileResultInfo", "compile_args", "declare_incremental_dir", "ghc_file_args", "haddock_from_interfaces", "run_ghc", "target_splice_env")
load("@prelude//linking:link_info.bzl", "LinkStyle")
load(
    "@prelude//haskell:toolchain.bzl",
    "HaskellToolchainInfo",
)
load(
    "@prelude//haskell:util.bzl",
    "attr_deps",
)

HaskellHaddockInfo = provider(
    fields = {
        "html": provider_field(typing.Any, default = None),
        "interface": provider_field(typing.Any, default = None),
    },
)

# The documentation of a library. `compiled` is the library's compile in
# `link_style`.
def haskell_haddock_lib(ctx: AnalysisContext, pkgname: str, link_style: LinkStyle, compiled: CompileResultInfo) -> Provider:
    haskell_toolchain = ctx.attrs._haskell_toolchain[HaskellToolchainInfo]

    iface = ctx.actions.declare_output("haddock-interface")
    odir = declare_incremental_dir(ctx, "haddock-html")

    # From the compile's interfaces, where haddock can, it runs no splices,
    # so it needs no dependency's library. Otherwise it compiles the
    # library's modules as `ghc --make` would, so its splices see what the
    # compile's do.
    from_interfaces = haddock_from_interfaces(ctx)
    if from_interfaces:
        splices = struct(final = set(), data_dirs = {})
    else:
        splices = target_splice_env(ctx, link_style, False)
    args = compile_args(
        ctx,
        link_style,
        enable_profiling = False,
        pkgname = pkgname,
        final = splices.final,
    )

    cmd = cmd_args(haskell_toolchain.haddock)
    cmd.add(cmd_args(args.args_for_cmd, format = "--optghc={}"))
    cmd.add(
        "--use-index",
        "doc-index.html",
        "--use-contents",
        "index.html",
        "--html",
        "--hoogle",
        "--no-warnings",
        "--dump-interface",
        iface.as_output(),
        "--odir",
        odir.as_output(),
        "--package-name",
        pkgname,
    )

    for lib in attr_deps(ctx):
        hi = lib.get(HaskellHaddockInfo)
        if hi != None:
            cmd.add("--read-interface", hi.interface)

    cmd.add(ctx.attrs.haddock_flags)

    source_entity = read_root_config("haskell", "haddock_source_entity", None)
    if source_entity:
        cmd.add("--source-entity", source_entity)

    if args.args_for_file:
        cmd.add(ghc_file_args(ctx, "args-" + args.variant + ".haskell_haddock_argsfile", cmd_args(args.args_for_file, format = "--optghc={}"), args.srcs))

    if from_interfaces:
        cmd.add("--no-compilation", "--optghc=-hidir", cmd_args(compiled.hi, format = "--optghc={}"))

    # Otherwise haddock compiles in a temporary directory of its own.
    run_ghc(ctx, cmd, splices, args.variant, "haddock-" + args.variant, "", [], "haskell_haddock")

    return HaskellHaddockInfo(interface = iface, html = odir)

def haskell_haddock_impl(ctx: AnalysisContext) -> list[Provider]:
    haskell_toolchain = ctx.attrs._haskell_toolchain[HaskellToolchainInfo]

    out = declare_incremental_dir(ctx, "haddock-html")

    cmd = cmd_args(haskell_toolchain.haddock)

    cmd.add(
        "--gen-index",
        "--gen-contents",
        "-o",
        out.as_output(),
    )

    dep_htmls = []
    for lib in attr_deps(ctx):
        hi = lib.get(HaskellHaddockInfo)
        if hi != None:
            cmd.add("--read-interface", hi.interface)
            dep_htmls.append(hi.html)

    cmd.add(ctx.attrs.haddock_flags)

    script = ctx.actions.declare_output("haddock-script")
    script_args = cmd_args([
        "#!/usr/bin/env bash",
        "set -ueo pipefail",
        cmd_args(cmd, delimiter = " ", quote = "shell"),
    ])
    for dir in dep_htmls:
        script_args.add(
            cmd_args(
                ["cp", "-Rf", cmd_args(dir, format = "{}/*"), out.as_output()],
                delimiter = " ",
            ),
        )
    ctx.actions.write(
        script,
        script_args,
        is_executable = True,
        allow_args = True,
    )

    ctx.actions.run(
        cmd_args(script, hidden = script_args),
        category = "haskell_haddock",
        no_outputs_cleanup = True,
    )

    return [DefaultInfo(default_outputs = [out])]

haskell_haddock = prelude_rule(
    name = "haskell_haddock",
    impl = haskell_haddock_impl,
    docs = """
        A `haskell_haddock()` rule generates Haddock documentation for
        the given Haskell dependencies. Extra flags can be passed to the
        `haddock` tool via `haddock_flags`.
    """,
    examples = None,
    further = None,
    attrs = (
        # @unsorted-dict-items
        {
            "deps": attrs.list(attrs.dep(), default = []),
            "deps_query": attrs.option(attrs.query(), default = None),
            "haddock_flags": attrs.list(attrs.arg(), default = []),
            "platform": attrs.option(attrs.string(), default = None),
        }
        | buck.licenses_arg()
        | buck.labels_arg()
        | buck.contacts_arg()
        | {
            "_cxx_toolchain": toolchains_common.cxx(),
            "_haskell_toolchain": toolchains_common.haskell(),
        }
    ),
)

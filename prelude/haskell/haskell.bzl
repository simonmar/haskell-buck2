# Copyright (c) Meta Platforms, Inc. and affiliates.
#
# This source code is dual-licensed under either the MIT license found in the
# LICENSE-MIT file in the root directory of this source tree or the Apache
# License, Version 2.0 found in the LICENSE-APACHE file in the root directory
# of this source tree. You may select, at your option, one of the
# above-listed licenses.

# Implementation of the Haskell build rules.

load("@prelude//:paths.bzl", "paths")
load("@prelude//:prelude_rule.bzl", "prelude_rule")
load("@prelude//cxx:archive.bzl", "make_archive")
load(
    "@prelude//cxx:cxx.bzl",
    "get_auto_link_group_specs",
)
load(
    "@prelude//cxx:cxx_context.bzl",
    "get_cxx_toolchain_info",
)
load(
    "@prelude//cxx:cxx_toolchain_types.bzl",
    "CxxToolchainInfo",
    "LinkerType",
    "PicBehavior",
)
load("@prelude//cxx:groups.bzl", "get_dedupped_roots_from_groups")
load(
    "@prelude//cxx:link_groups.bzl",
    "BuildLinkGroupsContext",
    "LinkGroupContext",
    "collect_linkables",
    "create_link_groups",
    "find_relevant_roots",
    "get_filtered_labels_to_links_map",
    "get_filtered_links",
    "get_link_group_info",
    "get_link_group_preferred_linkage",
    "get_public_link_group_nodes",
    "get_transitive_deps_matching_labels",
    "is_link_group_shlib",
)
load("@prelude//cxx:link_groups_types.bzl", "LINK_GROUP_MAP_ATTR")
load(
    "@prelude//cxx:linker.bzl",
    "LINKERS",
    "get_ignore_undefined_symbols_flags",
    "get_rpath_origin",
    "get_shared_library_flags",
)
load(
    "@prelude//cxx:preprocessor.bzl",
    "CPreprocessor",
    "CPreprocessorArgs",
    "cxx_inherited_preprocessor_infos",
    "cxx_merge_cpreprocessors",
)
load("@prelude//decls:common.bzl", "buck")
load("@prelude//decls:native_common.bzl", "native_common")
load("@prelude//decls:toolchains_common.bzl", "toolchains_common")
load(
    "@prelude//haskell:compile.bzl",
    "CompileResultInfo",
    "compile",
    "compile_args",
    "ghc_env",
    "data_dirs_env",
    "own_data_dirs",
    "dependency_libs",
)
load(
    "@prelude//haskell:compile_per_module.bzl",
    "advice_validations",
    "compile_per_module",
    "compiles_per_module",
)
load(
    "@prelude//haskell:haskell_haddock.bzl",
    "haskell_haddock_lib",
)
load(
    "@prelude//haskell:library_info.bzl",
    "HaskellLibraryInfo",
    "HaskellLibraryInfoTSet",
    "HaskellLibraryProvider",
    "HaskellModuleFiles",
)
load(
    "@prelude//haskell:link_info.bzl",
    "HaskellLinkInfo",
    "HaskellProfLinkInfo",
    "attr_link_style",
    "cxx_toolchain_link_style",
)
load(
    "@prelude//haskell:toolchain.bzl",
    "HaskellToolchainInfo",
    "in_build_env",
)
load(
    "@prelude//haskell:util.bzl",
    "attr_deps",
    "attr_deps_haskell_link_infos_sans_template_deps",
    "attr_deps_merged_link_infos",
    "attr_deps_profiling_link_infos",
    "attr_deps_shared_library_infos",
    "variant_name",
    "haskell_library_name",
    "haskell_library_unit_id",
    "is_haskell_src",
    "output_extensions",
    "src_to_module_name",
    "module_name_to_file",
    "srcs_to_pairs",
)
load(
    "@prelude//linking:link_groups.bzl",
    "gather_link_group_libs",
    "merge_link_group_lib_info",
)
load(
    "@prelude//linking:link_info.bzl",
    "Archive",
    "ArchiveContentsType",
    "ArchiveLinkable",
    "LibOutputStyle",
    "LinkArgs",
    "LinkInfo",
    "LinkInfos",
    "ObjectsLinkable",
    "LinkOrdering",
    "LinkStyle",
    "LinkedObject",
    "MergedLinkInfo",
    "SharedLibLinkable",
    "create_merged_link_info",
    "default_output_style_for_link_strategy",
    "get_lib_output_style",
    "get_link_args_for_strategy",
    "get_output_styles_for_linkage",
    "get_own_link_infos",
    "legacy_output_style_to_link_style",
    "map_to_link_infos",
    "process_link_strategy_for_pic_behavior",
    "process_output_style_for_pic_behavior",
    "set_link_info_link_whole",
    "to_link_strategy",
    "unpack_link_args",
)
load("@prelude//cxx:link.bzl", "cxx_link_shared_library")
load("@prelude//cxx:link_types.bzl", "link_options")
load("@prelude//linking:execution_preference.bzl", "LinkExecutionPreference")
load(
    "@prelude//linking:linkable_graph.bzl",
    "LinkableGraph",
    "create_linkable_graph",
    "create_linkable_graph_node",
    "create_linkable_node",
    "reduce_linkable_graph",
)
load(
    "@prelude//linking:linkables.bzl",
    "linkables",
)
load(
    "@prelude//linking:shared_libraries.bzl",
    "SharedLibraryInfo",
    "create_shared_libraries",
    "create_shlib_symlink_tree",
    "merge_shared_libraries",
    "traverse_shared_library_info",
)
load("@prelude//linking:types.bzl", "Linkage")
load(
    "@prelude//python:python.bzl",
    "PythonLibraryInfo",
)
load("@prelude//utils:argfile.bzl", "at_argfile")
load("@prelude//utils:utils.bzl", "filter_and_map_idx", "flatten")
load(":attrs.bzl", "haskell_common")

HaskellIndexingTSet = transitive_set()

# A list of hie dirs
HaskellIndexInfo = provider(
    fields = {
        "info": provider_field(typing.Any, default = None),  # dict[LinkStyle, HaskellIndexingTset]
    },
)

# The output style of the library variant that `link_style` names. This
# conversion goes away when the variants are keyed by LibOutputStyle (see the
# TODO about LinkStyle in haskell_library_impl).
def _to_lib_output_style(link_style: LinkStyle) -> LibOutputStyle:
    return default_output_style_for_link_strategy(to_link_strategy(link_style))

def _attr_preferred_linkage(ctx: AnalysisContext) -> Linkage:
    preferred_linkage = ctx.attrs.preferred_linkage

    # force_static is deprecated, but it has precedence over preferred_linkage
    if getattr(ctx.attrs, "force_static", False):
        preferred_linkage = "static"

    return Linkage(preferred_linkage)

# --

def _get_haskell_prebuilt_libs(ctx, link_style: LinkStyle, enable_profiling: bool) -> list[Artifact]:
    if link_style == LinkStyle("shared"):
        if enable_profiling:
            # Profiling doesn't support shared libraries
            return []

        return ctx.attrs.shared_libs.values()
    elif link_style == LinkStyle("static"):
        if enable_profiling:
            return ctx.attrs.profiled_static_libs
        return ctx.attrs.static_libs
    elif link_style == LinkStyle("static_pic"):
        if enable_profiling:
            return ctx.attrs.pic_profiled_static_libs
        return ctx.attrs.pic_static_libs
    else:
        fail("Unexpected LinkStyle: " + link_style.value)

# The package db of a prebuilt library, with just the library's package in
# it, made from its `conf` (see Note [Prebuilt package dbs]).
# The prebuilt library's db, and its library-less db, which names no
# libraries (see early_db in HaskellLibraryInfo).
def _prebuilt_db(ctx: AnalysisContext) -> (Artifact, Artifact):
    nolib_conf = ctx.actions.declare_output("nolib.conf")
    ctx.actions.run(
        cmd_args(ctx.attrs._library_less_conf[RunInfo], ctx.attrs.conf, nolib_conf.as_output()),
        category = "haskell_prebuilt_conf",
    )
    db = ctx.actions.declare_output("db", dir = True)
    nolib = ctx.actions.declare_output("db-nolib", dir = True)
    ctx.actions.run(
        cmd_args(
            "sh",
            "-c",
            'set -eu; db=$1; nolib=$2; conf=$3; nolib_conf=$4; shift 4; ' +
            'mkdir "$db" "$nolib"; cp "$conf" "$db/"; cp "$nolib_conf" "$nolib/"; ' +
            '"$@" recache --package-db "$db"; "$@" recache --package-db "$nolib"',
            "",
            db.as_output(),
            nolib.as_output(),
            ctx.attrs.conf,
            nolib_conf,
            ctx.attrs._haskell_toolchain[HaskellToolchainInfo].packager,
        ),
        category = "haskell_prebuilt_db",
        # ghc-pkg reads the global and user dbs too, unless GHC_PACKAGE_PATH
        # names others. An empty one names none.
        env = {"GHC_PACKAGE_PATH": ""},
    )
    return db, nolib

def haskell_prebuilt_library_impl(ctx: AnalysisContext) -> list[Provider]:
    db, nolib_db = _prebuilt_db(ctx)

    # MergedLinkInfo for both with and without profiling
    native_infos = []
    prof_native_infos = []

    haskell_infos = []
    shared_library_infos = []
    for dep in ctx.attrs.deps:
        used = False
        if HaskellLinkInfo in dep:
            used = True
            haskell_infos.append(dep[HaskellLinkInfo])
        li = dep.get(MergedLinkInfo)
        if li != None:
            used = True
            native_infos.append(li)
            if HaskellLinkInfo not in dep:
                prof_native_infos.append(li)
        if HaskellProfLinkInfo in dep:
            prof_native_infos.append(dep[HaskellProfLinkInfo].prof_infos)
        if SharedLibraryInfo in dep:
            used = True
            shared_library_infos.append(dep[SharedLibraryInfo])
        if PythonLibraryInfo in dep:
            used = True
        if not used:
            fail("Unexpected link info encountered")

    hlibinfos = {}
    prof_hlibinfos = {}
    hlinkinfos = {}
    prof_hlinkinfos = {}
    link_infos = {}
    prof_link_infos = {}
    for link_style in LinkStyle:
        libs = _get_haskell_prebuilt_libs(ctx, link_style, False)
        prof_libs = _get_haskell_prebuilt_libs(ctx, link_style, True)

        hlibinfo = HaskellLibraryInfo(
            name = ctx.attrs.name,
            db = db,
            early_db = nolib_db,
            import_dirs = ctx.attrs.import_dirs,
            stub_dirs = [],
            id = ctx.attrs.id,
            libs = libs,
            version = ctx.attrs.version,
            is_prebuilt = True,
            profiling_enabled = False,
        )
        prof_hlibinfo = HaskellLibraryInfo(
            name = ctx.attrs.name,
            db = db,
            early_db = nolib_db,
            import_dirs = ctx.attrs.import_dirs,
            stub_dirs = [],
            id = ctx.attrs.id,
            libs = prof_libs,
            version = ctx.attrs.version,
            is_prebuilt = True,
            profiling_enabled = True,
        )

        def archive_linkable(lib):
            return ArchiveLinkable(
                archive = Archive(artifact = lib),
                linker_type = LinkerType("gnu"),
            )

        def shared_linkable(lib):
            return SharedLibLinkable(
                lib = lib,
            )

        linkables = [(shared_linkable if link_style == LinkStyle("shared") else archive_linkable)(lib) for lib in libs]
        prof_linkables = [(shared_linkable if link_style == LinkStyle("shared") else archive_linkable)(lib) for lib in prof_libs]

        hlibinfos[link_style] = hlibinfo
        hlinkinfos[link_style] = ctx.actions.tset(
            HaskellLibraryInfoTSet,
            value = hlibinfo,
            children = [lib.info[link_style] for lib in haskell_infos],
        )
        prof_hlibinfos[link_style] = prof_hlibinfo
        prof_hlinkinfos[link_style] = ctx.actions.tset(
            HaskellLibraryInfoTSet,
            value = prof_hlibinfo,
            children = [lib.prof_info[link_style] for lib in haskell_infos],
        )
        link_infos[link_style] = LinkInfos(
            default = LinkInfo(
                pre_flags = ctx.attrs.exported_linker_flags,
                post_flags = ctx.attrs.exported_post_linker_flags,
                linkables = linkables,
            ),
        )
        prof_link_infos[link_style] = LinkInfos(
            default = LinkInfo(
                pre_flags = ctx.attrs.exported_linker_flags,
                post_flags = ctx.attrs.exported_post_linker_flags,
                linkables = prof_linkables,
            ),
        )

    haskell_link_infos = HaskellLinkInfo(
        info = hlinkinfos,
        prof_info = prof_hlinkinfos,
    )
    haskell_lib_provider = HaskellLibraryProvider(
        lib = hlibinfos,
        prof_lib = prof_hlibinfos,
    )

    # The link info that will be used when this library is a dependency of a non-Haskell
    # target (e.g. a cxx_library()). We need to pick the profiling libs if we're in
    # profiling mode.
    default_link_infos = prof_link_infos if ctx.attrs.enable_profiling else link_infos
    default_native_infos = prof_native_infos if ctx.attrs.enable_profiling else native_infos
    merged_link_info = create_merged_link_info(
        ctx,
        # We don't have access to a CxxToolchain here (yet).
        # Give that it's already built, this doesn't mean much, use a sane default.
        pic_behavior = PicBehavior("supported"),
        link_infos = {_to_lib_output_style(s): v for s, v in default_link_infos.items()},
        exported_deps = default_native_infos,
    )

    prof_merged_link_info = create_merged_link_info(
        ctx,
        # We don't have access to a CxxToolchain here (yet).
        # Give that it's already built, this doesn't mean much, use a sane default.
        pic_behavior = PicBehavior("supported"),
        link_infos = {_to_lib_output_style(s): v for s, v in prof_link_infos.items()},
        exported_deps = prof_native_infos,
    )

    solibs = {}
    for soname, lib in ctx.attrs.shared_libs.items():
        solibs[soname] = LinkedObject(output = lib, unstripped_output = lib)
    shared_libs = create_shared_libraries(ctx, solibs)

    # The executables that depend on this library have its runtime_shared_libs
    # in their symlink trees of shared libraries, along with its shared_libs.
    # The linkable graph only has the shared_libs, so nothing is linked
    # against the runtime_shared_libs.
    for soname, lib in ctx.attrs.runtime_shared_libs.items():
        solibs[soname] = LinkedObject(output = lib, unstripped_output = lib)
    runtime_shared_libs = create_shared_libraries(ctx, solibs)

    linkable_graph = create_linkable_graph(
        ctx,
        node = create_linkable_graph_node(
            ctx,
            linkable_node = create_linkable_node(
                ctx = ctx,
                exported_deps = ctx.attrs.deps,
                link_infos = {_to_lib_output_style(s): v for s, v in link_infos.items()},
                shared_libs = shared_libs,
                default_soname = None,
            ),
        ),
        deps = ctx.attrs.deps,
    )

    inherited_pp_info = cxx_inherited_preprocessor_infos(ctx.attrs.deps)
    own_pp_info = CPreprocessor(
        args = CPreprocessorArgs(args = flatten([["-isystem", d] for d in ctx.attrs.cxx_header_dirs])),
    )

    return [
        DefaultInfo(),
        haskell_lib_provider,
        cxx_merge_cpreprocessors(ctx.actions, [own_pp_info], inherited_pp_info),
        merge_shared_libraries(
            ctx.actions,
            runtime_shared_libs,
            shared_library_infos,
        ),
        merge_link_group_lib_info(deps = ctx.attrs.deps),
        haskell_link_infos,
        merged_link_info,
        HaskellProfLinkInfo(
            prof_infos = prof_merged_link_info,
        ),
        linkable_graph,
    ]

def _srcs_to_objfiles(ctx: AnalysisContext, odir: Artifact, osuf: str) -> list[Artifact]:
    objfiles = []
    for modl, src in srcs_to_pairs(ctx.attrs.srcs):
        # Don't link boot sources, as they're only meant to be used for compiling.
        if is_haskell_src(src):
            objfiles.append(odir.project(module_name_to_file(modl, osuf)))
    return objfiles

# The packager is the rest of the arguments: it may be a command with
# arguments of its own.
_REGISTER_PACKAGE = """\
set -eu
DB=$1
PKGCONF=$2
ALWAYS_USE_CACHE=$3
FORCE=$4
shift 4
"$@" init "$DB"
"$@" register --package-conf "$DB" --no-expand-pkgroot $ALWAYS_USE_CACHE $FORCE "$PKGCONF"
"""

# Shared libraries that GHC can load: a directory of them, and their names,
# for `-lNAME` or a package's extra-libraries, in dependency order, each
# after the ones it depends on.
_NamedNativeLibs = record(
    dir = Artifact,
    names = list[str],
)

# Create a package
#
# The way we use packages is a bit strange. We're not using them
# at link time at all: all the linking info is in the
# HaskellLibraryInfo and we construct linker command lines
# manually. Packages are used for:
#
#  - finding .hi files at compile time
#
#  - symbol namespacing (so that modules with the same name in
#    different libraries don't clash).
#
#  - controlling module visibility: only dependencies that are
#    directly declared as dependencies may be used
#
#  - Template Haskell: the compiler needs to load libraries itself
#    at compile time, so it uses the package specs to find out
#    which libraries and where.
def _make_package(
    ctx: AnalysisContext,
    link_style: LinkStyle,
    pkgname: str,
    libname: str,
    hlis: list[HaskellLibraryInfo],
    hi: list[Artifact],
    lib: list[Artifact],
    # Libraries whose directories go in dynamic-library-dirs, where a
    # dynamically linked GHC looks for the package's library. Like `lib`, it
    # is ignored for an early or library-less package.
    dynamic_lib: list[Artifact],
    enable_profiling: bool,
    # The directory, relative to the target's outputs, that the interfaces are
    # written to (see import_dir on CompileResultInfo). 
    import_dir: str,
    # Every library this one depends on, when it re-exports modules: the
    # package the module is defined in may be one that the dependency re-exports it
    # from, and ghc-pkg has to find it.
    all_hlis: list[HaskellLibraryInfo] = [],
    # See HaskellLibraryInfo.early_db
    early: bool = False,
    library_less: bool = False,
    # The library's native libraries, which GHC's interpreter loads before
    # the library (see Note [Native libraries in package dbs]). Like `lib`,
    # they are ignored for an early or library-less package.
    native_libs: [_NamedNativeLibs, None] = None,
) -> Artifact:
    variant = variant_name(link_style, enable_profiling)
    db_variant = ("early-" if early else "nolib-" if library_less else "") + variant

    # Don't expose boot sources, as they're only meant to be used for compiling.
    modules = [x for x, src in srcs_to_pairs(ctx.attrs.srcs) if is_haskell_src(src)]

    # At a fixed path: the conf gives the directories it names from the db's
    # own location (${pkgroot}).
    db = ctx.actions.declare_output("db-" + db_variant, has_content_based_path = False)

    # The package names the directories of the interfaces and libraries it
    # was given, wherever they are, by their paths relative to ${pkgroot}: the
    # directory that the package db is in.
    def pkgroot_path(artifact: Artifact, parent: int = 0) -> cmd_args:
        return cmd_args(artifact, parent = parent, relative_to = (db, 1), format = '"${pkgroot}/{}"')

    # An early db mustn't depend on the target's interfaces. It is registered
    # before any of the target's modules compile, so that a dependent's module
    # can compile as soon as the interfaces it imports exist. So it refers to 
    # the directory that the interfaces are written to by its path (`import_dir`),
    # rather than by an artifact.
    #
    # It also has to use only that one directory, because GHC's dependency
    # analysis accepts interfaces that don't exist yet _only_ when a package has
    # a single import directory.
    #
    # Every other db names its interfaces using the `hi` artifacts, which is
    # a lot simpler. 
    if early:
        import_dirs = cmd_args('"${pkgroot}/' + import_dir + '"')
    else:
        import_dirs = cmd_args([pkgroot_path(d) for d in hi], delimiter = ", ")
    native_dirs = [pkgroot_path(native_libs.dir)] if native_libs != None else []
    library_dirs = cmd_args([pkgroot_path(l, parent = 1) for l in lib] + native_dirs, delimiter = ", ")

    # Reexports are identified by the unit ID they come from, and are sorted
    # by module name to match Cabal's behaviour.
    reexports = []
    for new_name, (origin, original_name) in sorted(ctx.attrs.reexported_modules.items()):
        if origin == None:
            origin_id = pkgname
        else:
            provider = origin.get(HaskellLibraryProvider)
            origin_id = (provider.prof_lib if enable_profiling else provider.lib)[link_style].id
        reexports.append("{} from {}:{}".format(new_name, origin_id, original_name))

    conf = [
        "name: " + (ctx.attrs.package_name or pkgname),
        "version: " + (ctx.attrs.package_version or "1.0.0"),
        "id: " + pkgname,
        "key: " + pkgname,
        "exposed: " + ("True" if ctx.attrs.exposed else "False"),
        "exposed-modules: " + ", ".join([m for m in modules if m not in ctx.attrs.hidden_modules] + reexports),
        "hidden-modules: " + ", ".join(ctx.attrs.hidden_modules),
        cmd_args("import-dirs: ", import_dirs, delimiter = ""),
        "depends: " + ", ".join([lib.id for lib in hlis]),
    ]
    if not early and not library_less:
        conf += [
            cmd_args("library-dirs: ", library_dirs, delimiter = ""),
            "extra-libraries: " + ", ".join((native_libs.names if native_libs != None else []) + [libname]),
            cmd_args("dynamic-library-dirs: ", cmd_args([pkgroot_path(l, parent = 1) for l in dynamic_lib] + native_dirs, delimiter = ", "), delimiter = ""),
        ]
    pkg_conf = ctx.actions.write("pkg-" + db_variant + ".conf", conf)

    # ghc-pkg can check dependencies and re-exports using the unit IDs
    # and module lists in the early dbs. A dependency's final db also
    # records the content-based path of its library. Using that db here
    # would repeat this registration whenever the library changes, even
    # if its ABI stays the same.
    #
    # Several packages can share a db. List it only once to keep
    # GHC_PACKAGE_PATH short.
    db_deps = list(set([x.early_db or x.db for x in hlis + all_hlis]))

    # So that ghc-pkg can find the DBs for the dependencies. We might
    # be able to use flags for this instead, but this works.
    ghc_package_path = cmd_args(
        db_deps,
        delimiter = ":",
    )

    haskell_toolchain = ctx.attrs._haskell_toolchain[HaskellToolchainInfo]

    # --always-use-cache is a custom option to ghc-pkg that tells it to ignore the
    # modification time on the package cache and use it anyway. This is useful in
    # RE where file modification times can't be relied upon; without this option
    # ghc-pkg will fall back to reading all the package configs which is much
    # slower.
    if haskell_toolchain.support_always_use_cache:
        use_cache_arg = "--always-use-cache"
    else:
        use_cache_arg = ""

    ctx.actions.run(
        cmd_args(
            [
                "sh",
                "-c",
                _REGISTER_PACKAGE,
                "",
                db.as_output(),
                pkg_conf,
                use_cache_arg,
                "--force" if early else "",
                haskell_toolchain.packager,
            ],
            # needs hi, because ghc-pkg checks that the .hi files exist
            hidden = [] if early else hi if library_less else hi + lib + dynamic_lib + ([native_libs.dir] if native_libs != None else []),
        ),
        category = "haskell_package",
        identifier = db_variant,
        env = {"GHC_PACKAGE_PATH": ghc_package_path} if db_deps else {},
    )

    return db

# The library built in one variant: its compile, and what was linked from it.
Library = record(
    link_style = LinkStyle,
    compiled = CompileResultInfo,
    libs = list[Artifact],
    solibs = dict[str, LinkedObject],
    link_infos = LinkInfos,
)

HaskellLibBuildOutput = record(
    library = Library,
    hlib = HaskellLibraryInfo,
)

def _get_haskell_shared_library_name_linker_flags(linker_type: LinkerType, soname: str) -> list[str]:
    if linker_type == LinkerType("gnu"):
        return ["-Wl,-soname,{}".format(soname)]
    elif linker_type == LinkerType("darwin"):
        # Passing `-install_name @rpath/...` or
        # `-Xlinker -install_name -Xlinker @rpath/...` instead causes
        # ghc-9.6.3: panic! (the 'impossible' happened)
        return ["-Wl,-install_name,@rpath/{}".format(soname)]
    else:
        fail("Unknown linker type '{}'.".format(linker_type))

# The shared libraries of a target's native dependencies, and of their
# dependencies in turn. A library's package db names them (see Note [Native
# libraries in package dbs]).
#
# It leaves out the shared libraries of the target's Haskell dependencies,
# whose own package dbs name theirs.
def _native_libs(ctx: AnalysisContext) -> SharedLibraryInfo:
    return merge_shared_libraries(ctx.actions, deps = [d[SharedLibraryInfo] for d in ctx.attrs.deps if SharedLibraryInfo in d and HaskellLinkInfo not in d])

# _link_library() and _register_library() are invoked once for each variant
# that the library builds (see Note [Link styles and profiling]).
def _link_library(
    ctx,
    libname: str,
    nlis: list[MergedLinkInfo],  # native link infos from all deps
    link_style: LinkStyle,
    enable_profiling: bool,
    # The variant's compile. For "shared", this may be the dynamic view of
    # a static compile (see _dynamic_view).
    compiled: CompileResultInfo,
) -> Library:
    linker_info = ctx.attrs._cxx_toolchain[CxxToolchainInfo].linker_info

    # Link the objects into a library
    haskell_toolchain = ctx.attrs._haskell_toolchain[HaskellToolchainInfo]

    osuf, _hisuf = output_extensions(link_style, enable_profiling)

    solibs = {}
    variant = variant_name(link_style, enable_profiling)

    if link_style == LinkStyle("shared"):
        # A profiled shared library has its own soname, as in GHC's
        # libHS<pkg>_p-ghc<version>.so, because an executable's shared
        # libraries are found by soname.
        libfile = "lib" + libname + ("_p" if enable_profiling else "") + "." + LINKERS[linker_info.type].default_shared_library_extension
    else:
        libfile = "lib" + libname + ".a"

    lib_short_path = paths.join("lib-{}".format(variant), libfile)

    objfiles = _srcs_to_objfiles(ctx, compiled.objects, osuf)

    if link_style == LinkStyle("shared"):
        lib = ctx.actions.declare_output(lib_short_path)
        link = cmd_args(
            [haskell_toolchain.linker]
            + [haskell_toolchain.linker_flags]
            + [ctx.attrs.linker_flags]
            + ["-o", lib.as_output()]
            + [
                "-package-env=-",
                get_shared_library_flags(linker_info.type),
                "-dynamic",
                cmd_args(
                    _get_haskell_shared_library_name_linker_flags(linker_info.type, _soname(ctx, libfile)),
                    prepend = "-optl",
                ),
            ]
            # The objects of its internal_deps are part of it, as in its archive.
            + [objfiles, _internal_objects(ctx, LinkStyle("shared"), enable_profiling)],
            hidden = compiled.stubs,
        )

        # Without -prof, GHC links a profiled shared library against the
        # unprofiled shared libraries of its own packages, such as base. On
        # macOS, each symbol that a shared library imports is bound to the
        # library that it was linked against. So the library's profiled code
        # would call unprofiled code in base, which expects closures of a
        # different layout.
        if enable_profiling:
            link.add("-prof")

        infos = get_link_args_for_strategy(
            ctx.actions,
            ctx.label,
            linker_info,
            nlis,
            to_link_strategy(LinkStyle("shared")),
            prefer_stripped = False,
            transformation_spec_context = None,
        )
        # Wrap linker args that we pass to GHC as `-optl=X`, not `-optl X`:
        # if X is an argsfile (@file) we want it passed literally to
        # the C compiler rather than GHC expanding it which wouldn't wrap
        # each argument in `-optl`. We do the same thing for `-optP` and
        # `-optc` in compile_args().
        link.add(cmd_args(unpack_link_args(infos), format = "-optl={}"))
        ctx.actions.run(
            in_build_env(link, haskell_toolchain.link_env),
            category = "haskell_link",
            identifier = variant,
            # GHC links with the C toolchain's linker, so a link is as heavy
            # as one of its own.
            weight = linker_info.link_weight,
        )

        solibs[_soname(ctx, libfile)] = LinkedObject(output = lib, unstripped_output = lib)
        link_infos = LinkInfos(default = LinkInfo(
            pre_flags = ctx.attrs.exported_linker_flags,
            linkables = [SharedLibLinkable(lib = lib)],
        ))
        libs = [lib]

    else:  # static flavours
        # TODO: avoid making an archive for a single object, like cxx does
        # (but would that work with Template Haskell?)
        archive = make_archive(ctx, lib_short_path, objfiles + _internal_objects(ctx, link_style, enable_profiling))
        lib = archive.artifact
        libs = [lib] + (archive.external_objects if archive.archive_contents_type == ArchiveContentsType("thin") else [])
        link_infos = LinkInfos(
            default = LinkInfo(
                pre_flags = ctx.attrs.exported_linker_flags,
                linkables = [
                    ArchiveLinkable(
                        archive = archive,
                        linker_type = linker_info.type,
                        link_whole = ctx.attrs.link_whole,
                    ),
                ],
            ),
        )

    return Library(
        link_style = link_style,
        compiled = compiled,
        libs = libs,
        solibs = solibs,
        link_infos = link_infos,
    )

def _register_library(
    ctx,
    libname: str,
    pkgname: str,
    hlis: list[HaskellLinkInfo],  # haskell link infos from all deps
    enable_profiling: bool,
    # The library's native libraries (see _native_libs), named for its
    # package db (see Note [Native libraries in package dbs]).
    native_libs: [_NamedNativeLibs, None],
    library: Library,
    # The splice variant of `library`: the variant whose code GHC loads when
    # a splice in a module compiled against `library` runs this library's
    # code. It may be `library` itself (see Note [Link styles and
    # profiling]).
    splice_variant: Library,
) -> HaskellLibBuildOutput:
    link_style = library.link_style
    compiled = library.compiled
    linfos = [x.prof_info if enable_profiling else x.info for x in hlis]

    # only gather direct dependencies
    uniq_infos = [x[link_style].value for x in linfos]
    all_hlis = [lib for x in linfos for lib in x[link_style].traverse()] if ctx.attrs.reexported_modules else []
    below = ctx.actions.tset(HaskellLibraryInfoTSet, children = [x[link_style] for x in linfos])

    # The package names the variant's own interfaces, stubs and libraries,
    # and those of its splice variant. Its library-dirs names only the
    # variant's own library, because listing both can confuse a profiled
    # external interpreter. GHC's internal interpreter finds a shared splice
    # variant's library through dynamic-library-dirs instead. When the
    # variant is its own splice variant, or both come from one -dynamic-too
    # compile, they share some files, so each file is named only once.
    def unique(xs: list) -> list:
        return list(set(xs))

    import_artifacts = unique([compiled.hi, splice_variant.compiled.hi])
    stub_dirs = unique([compiled.stubs, splice_variant.compiled.stubs])
    all_libs = unique(library.libs + splice_variant.libs)

    # The library's native libraries are among its `libs`, so that whatever
    # may load the library has them too.
    if native_libs != None:
        all_libs.append(native_libs.dir)

    db = _make_package(
        ctx,
        link_style,
        pkgname,
        libname,
        uniq_infos,
        import_artifacts,
        [library.libs[0]],
        [splice_variant.libs[0]],
        enable_profiling = enable_profiling,
        import_dir = compiled.import_dir,
        all_hlis = all_hlis,
        native_libs = native_libs,
    )

    hlib = HaskellLibraryInfo(
        name = pkgname,
        db = db,
        id = pkgname,
        import_dirs = import_artifacts,
        stub_dirs = stub_dirs,
        libs = all_libs,
        data_dirs = own_data_dirs(ctx),
        version = ctx.attrs.package_version or "1.0.0",
        is_prebuilt = False,
        profiling_enabled = enable_profiling,
        **_per_module_fields(ctx, link_style, pkgname, libname, uniq_infos, compiled, enable_profiling = enable_profiling, all_hlis = all_hlis, hi = import_artifacts, below = below)
    )

    return HaskellLibBuildOutput(library = library, hlib = hlib)

# `flags`, GHC's flags, split into those for GHC itself and the sections
# for its runtime system (`+RTS ... -RTS`).
def _split_rts(flags: list) -> (list, list):
    ghc = []
    rts = []
    in_rts = False
    for f in flags:
        # compiler_flags may contain macros, which aren't strings, so each
        # flag is compared by its text. str() puts that in quotes.
        text = str(f).strip('"')
        if text == "+RTS":
            in_rts = True
        if in_rts:
            rts.append(f)
        else:
            ghc.append(f)
        if text == "-RTS":
            in_rts = False
    return ghc, rts

# The [repl] sub-target of a target, with `unit_id` as its unit id (see
# Note [REPL units]). 

# Its output is a GHC response file with the options of the target as one 
# home unit of a GHCi or HLS session. `buck2 run` starts
# GHCi on the target alone. `native_libs` are the target's own native
# libraries, named for GHC (see _named_native_libs).
def _repl(ctx: AnalysisContext, unit_id: str, native_libs: [_NamedNativeLibs, None]) -> list[Provider]:
    args = compile_args(ctx, _splice_variant_style(ctx, LinkStyle("static")), False, unit_id)
    haskell_toolchain = ctx.attrs._haskell_toolchain[HaskellToolchainInfo]

    # GHC reads options for its runtime system (`+RTS ... -RTS`) only from its
    # command line, not from a response file, so [repl] passes them there.
    # A session of several units, from repl.bxl, has none.
    ghc_flags, rts_flags = _split_rts(list(haskell_toolchain.compiler_flags) + list(ctx.attrs.compiler_flags))

    # The roots of the sources, which GHC searches for the unit's modules.
    # This is where HLS finds a home unit's modules. A source whose path
    # doesn't end in its module's path (Main.hs for module Main.Util, say)
    # has no root that GHC could find it under.
    roots = {}
    for m, src in srcs_to_pairs(ctx.attrs.srcs):
        module_path = m.replace(".", "/")
        stem = paths.split_extension(src.short_path)[0]
        if is_haskell_src(src) and stem.endswith(module_path):
            roots[stem.removesuffix(module_path)] = cmd_args(src, parent = len(m.split(".")), format = "-i{}")

    # The target has no package to name its own native libraries, so the
    # unit names them for GHCi. Its Haskell dependencies' native libraries
    # are named by their package dbs (see Note [Native libraries in package
    # dbs]).
    native_flags = [cmd_args(native_libs.dir, format = "-L{}")] + ["-l" + n for n in native_libs.names] if native_libs != None else []
    static_lib = _repl_static_c(ctx, unit_id)
    if static_lib != None:
        native_flags += [cmd_args(static_lib, parent = 1, format = "-L{}"), "-lrepl-" + unit_id]

    # Whatever a session writes for the unit, such as .hie files with
    # -fwrite-ide-info or objects with -fobject-code, goes under buck-out,
    # Otherwise it will be written next to the sources! It's fine to have an 
    # unmanaged directory like this under buck2, it'll get cleaned up 
    # by `buck2 clean` etc. 
    output_dir = ["-outputdir", "buck-out/repl/" + unit_id]
    unit_args = cmd_args(ghc_flags, args.args_for_file, roots.values(), native_flags, output_dir, args.srcs)
    unit, _ = ctx.actions.write("repl/" + unit_id + ".rsp", unit_args, allow_args = True, with_inputs = True)

    # GHCi runs with the target's build tools on PATH, and the variables of
    # its data dirs, which its Paths_<pkg> modules and those of its
    # dependencies read, as `cabal repl` does. The unit's paths are relative
    # to the project's root, so GHCi runs there. `buck2 run` gives the unit
    # file's absolute path, whose part before buck-out is the root.
    env = ghc_env(ctx, "repl-tools")
    data_dirs = data_dirs_env(ctx)
    script = env.script + "".join(['export {}="$1"; shift; '.format(var) for var in data_dirs])
    run = cmd_args(
        "sh", "-c", script + 'case "$1" in /*) cd "${1%%/buck-out/*}";; esac; shift; exec "$@"', "sh",
        env.args, data_dirs.values(), unit,
        cmd_args(haskell_toolchain.compiler, "--interactive", rts_flags, cmd_args(unit, format = "@{}"), hidden = unit_args),
    )
    return [DefaultInfo(default_output = unit, other_outputs = [unit_args]), RunInfo(args = run)]

# GHCi can't load static libraries, so make a shared library from all the
# object code that the target depends on that is not already in a shared
# library: the target's own C/C++ code (its internal_deps), and the archives
# and objects of its C/C++ dependencies.
#
# If there's nothing to put in the shared library, return None.
def _repl_static_c(ctx: AnalysisContext, unit_id: str) -> [Artifact, None]:
    # The objects of the internal_deps, taken from the static_pic variant,
    # which every library builds.
    internal = _internal_objects(ctx, LinkStyle("static_pic")) if getattr(ctx.attrs, "internal_deps", None) else []
    nlis = [d[MergedLinkInfo] for d in ctx.attrs.deps if MergedLinkInfo in d and HaskellLinkInfo not in d]
    linker_info = ctx.attrs._cxx_toolchain[CxxToolchainInfo].linker_info
    dep_infos = map_to_link_infos([get_link_args_for_strategy(ctx.actions, ctx.label, linker_info, nlis, to_link_strategy(LinkStyle("shared")), prefer_stripped = False, transformation_spec_context = None)]) if nlis else []
    # GHCi loads a dependency's shared library itself, so only archives and
    # objects go in this library.
    static = [l for i in dep_infos for l in i.linkables if hasattr(l, "archive") or hasattr(l, "objects")]
    if not internal and not static:
        return None
    infos = ([LinkInfo(linkables = [ObjectsLinkable(objects = internal, linker_type = linker_info.type)])] if internal else []) + dep_infos

    # The objects can use symbols that aren't in this library, such as those
    # of GHC's runtime system or of another Haskell package's C code. GHCi has
    # those loaded already when it loads this library. macOS's linker rejects
    # undefined symbols in a shared library unless it is told to leave them
    # to the dynamic loader, whereas Linux's linkers accept them by default.
    undefined_flags = get_ignore_undefined_symbols_flags(linker_info.type) if linker_info.type == LinkerType("darwin") else []
    libfile = "librepl-" + unit_id + "." + LINKERS[linker_info.type].default_shared_library_extension
    linked = cxx_link_shared_library(
        ctx = ctx,
        output = "repl/" + libfile,
        name = libfile,
        opts = link_options(
            # Nothing in the library refers to its archives, so they are
            # linked whole, or the linker would leave them out.
            links = [LinkArgs(flags = undefined_flags), LinkArgs(infos = [set_link_info_link_whole(i) for i in infos])],
            link_execution_preference = LinkExecutionPreference("any"),
            category_suffix = "haskell_repl",
            identifier = unit_id,
        ),
    )
    return linked.linked_object.output

# The shared libraries that a profiled executable that depends on `dep`
# needs at runtime, by way of `dep`. A Haskell library gives its profiled
# shared libraries, when it has them, and a native library gives its
# ordinary ones.
def _prof_shared_libs(dep: Dependency) -> SharedLibraryInfo:
    prof = dep.get(HaskellProfLinkInfo)
    if prof != None and prof.prof_shared_libs != None:
        return prof.prof_shared_libs
    return dep[SharedLibraryInfo]

# The shared libraries in `info`, each after the ones that it depends on.
def _dependencies_first(info: SharedLibraryInfo) -> list:
    if not info.set:
        return []
    seen = set()
    libs = []
    # A topological traversal visits each node before its children.
    for node in reversed(list(info.set.traverse(ordering = "topological"))):
        for lib in node.libraries:
            soname = lib.soname.ensure_str()
            if soname not in seen:
                seen.add(soname)
                libs.append(lib)
    return libs

# The shared libraries in `info`, named for GHC, or None if there are none.
# GHC only finds a library as libNAME.so (on Linux), so each library is
# linked into the directory under that form of its soname: libver.so.1, say,
# as liblibver.so.1.so, named libver.so.1. The dynamic loader still knows a
# loaded library by its soname, so it finds it loaded when another library
# needs it.
def _named_native_libs(ctx: AnalysisContext, info: SharedLibraryInfo) -> [_NamedNativeLibs, None]:
    libs = _dependencies_first(info)
    if not libs:
        return None
    ext = LINKERS[ctx.attrs._cxx_toolchain[CxxToolchainInfo].linker_info.type].default_shared_library_extension
    names = []
    links = {}
    for lib in libs:
        name = lib.soname.ensure_str().replace("/", "_")
        names.append(name)
        links["lib" + name + "." + ext] = lib.lib.output
    return _NamedNativeLibs(dir = ctx.actions.symlinked_dir("native-libs", links), names = names)

# The link style of the splice variant of a variant with this link style,
# whether profiled or not (see Note [Link styles and profiling]). Where this
# returns the style unchanged, a non-profiled variant is its own splice
# variant.
def _splice_variant_style(ctx: AnalysisContext, link_style: LinkStyle) -> LinkStyle:
    dynamic_ghc = ctx.attrs._haskell_toolchain[HaskellToolchainInfo].dynamic_ghc
    return LinkStyle("shared") if dynamic_ghc else link_style

# Given a compilation built with -dynamic-too, produce a `CompileResultInfo`
# that sees the "extra" dynamic interface files as the primary ones. The
# objects need no change, because the shared variant's link takes the .dyn_o
# files from the same directory.
def _dynamic_view(compiled: CompileResultInfo) -> CompileResultInfo:
    modules = None
    if compiled.modules != None:
        modules = {m: HaskellModuleFiles(hi = f.dyn_hi, abi = f.abi) for m, f in compiled.modules.items()}
    return CompileResultInfo(
        objects = compiled.objects,
        hi = compiled.hi,
        stubs = compiled.stubs,
        hie = compiled.hie,
        import_dir = compiled.import_dir,
        modules = modules,
        closures = compiled.closures,
        dynamic_objects = compiled.dynamic_objects,
        advice = compiled.advice,
        diagnostics = compiled.diagnostics,
    )

# The HaskellLibraryInfo fields that per-module compiles of a library's
# dependents use (see library_info.bzl). They are filled in for every
# library, whether or not it is itself compiled per-module, because any of
# its dependents might be:
#
# - For a library built with --make: its library-less db, and `below`.
# - For a library compiled per-module: its early db, the files of each of
#   its modules, and their closure sets.
def _per_module_fields(
        ctx: AnalysisContext,
        link_style: LinkStyle,
        pkgname: str,
        libname: str,
        hlis: list[HaskellLibraryInfo],
        compiled: CompileResultInfo,
        enable_profiling: bool = False,
        all_hlis: list[HaskellLibraryInfo] = [],
        hi: list[Artifact] = [],
        below: [TransitiveSet, None] = None) -> dict:
    if compiled.modules == None:
        # Built with --make: the library-less db its per-module dependents
        # compile against, and its dependencies.
        return {
            "below": below,
            "early_db": _make_package(ctx, link_style, pkgname, libname, hlis, hi, [], [], enable_profiling = enable_profiling, import_dir = compiled.import_dir, all_hlis = all_hlis, library_less = True),
        }
    return {
        "early_db": _make_package(ctx, link_style, pkgname, libname, hlis, [], [], [], enable_profiling = enable_profiling, import_dir = compiled.import_dir, all_hlis = all_hlis, early = True),
        "modules": compiled.modules,
        "closures": compiled.closures,
    }

def _soname(ctx: AnalysisContext, libfile: str) -> str:
    # The soname of the library's shared library, whose file is `libfile`.
    return ctx.attrs.soname or libfile

def _internal_objects(ctx: AnalysisContext, link_style: LinkStyle, enable_profiling: bool = False) -> list[Artifact]:
    # The objects of the library's internal_deps (its prof_internal_deps, if
    # it has them, when profiled), which its archive has in it as well as its
    # own.
    objects = []
    deps = ctx.attrs.prof_internal_deps if enable_profiling and ctx.attrs.prof_internal_deps else ctx.attrs.internal_deps
    for dep in deps:
        infos = get_own_link_infos(dep[MergedLinkInfo], to_link_strategy(link_style))
        if infos == None:
            fail("{}: internal dependency {} has nothing to link for {} linking".format(ctx.label, dep.label, link_style.value))
        for linkable in infos.default.linkables:
            if not hasattr(linkable, "objects"):
                fail("{}: internal dependency {} isn't objects, which the library's archive can include (use_archive = False, for a cxx_library)".format(ctx.label, dep.label))
            objects.extend(linkable.objects)
    return objects

def _exported_link_infos(ctx: AnalysisContext, enable_profiling: bool) -> list[MergedLinkInfo]:
    # The link infos of the library's dependencies, but not of its
    # internal_deps.
    return filter(None, [
        (d.get(HaskellProfLinkInfo).prof_infos if enable_profiling and d.get(HaskellProfLinkInfo) else d.get(MergedLinkInfo))
        for d in ctx.attrs.deps
    ])

# A file of all the messages, such as warnings, that GHC gave when compiling
# the target's modules per-module. They are kept with each module's outputs,
# so a module that buck2 didn't compile again, or found in a cache, still has
# its messages here.
#
# A target compiled with --make has no such file. Its compile keeps its
# previous outputs and compiles only the modules that changed, so the file
# would have only those modules' messages, in no fixed order, and a cache
# would keep whichever ones it happened to have.
def _diagnostics(ctx: AnalysisContext, compiled: CompileResultInfo) -> Artifact:
    out = ctx.actions.declare_output("diagnostics.txt")
    ctx.actions.run(
        cmd_args("sh", "-c", 'out="$1"; shift; cat "$@" > "$out"', "sh", out.as_output(), compiled.diagnostics),
        category = "haskell_diagnostics",
    )
    return out

_Variants = record(
    # The styles that we make packages available for, each mapped to
    # whether we also make it available for linking. A style that isn't
    # available for linking is only used at *compile time* by later
    # compiles, e.g. for compiling splices.
    styles = dict[LinkStyle, bool],

    # The preferred linkage of the library's link infos in this mode.
    linkage = Linkage,

    # Whether the shared variant comes from the compile of the static style
    # that executables use, with -dynamic-too.
    shared_from_static = bool,
)

# Compute a library's variants for both unprofiled (False) and profiled (True).
# `consumed_static_link_style` is the style a statically linked
# executable uses: either "static", or "static_pic"
def _library_variants(ctx: AnalysisContext, preferred_linkage: Linkage, consumed_static_link_style: LinkStyle) -> dict[bool, _Variants]:
    def styles(linkage: Linkage) -> list[LinkStyle]:
        return [legacy_output_style_to_link_style(o) for o in get_output_styles_for_linkage(linkage)]

    linked = styles(preferred_linkage)
    profiled_shared = ctx.attrs._haskell_toolchain[HaskellToolchainInfo].profiled_shared

    # The library always builds profiled static and static_pic variants,
    # whatever its preferred_linkage. A profiled executable that is linked
    # statically links one of these archives, even when the library is
    # otherwise only linked shared (preferred_linkage "shared").
    #
    # With the toolchain's profiled_shared, the library also builds a profiled
    # shared variant. It always builds one, because the profiled shared
    # variants of the libraries that depend on it need its package. But a
    # profiled executable that is linked shared links the profiled shared
    # library only when the library also has an unprofiled shared variant.
    # Otherwise the executable links the profiled archive, as an unprofiled
    # executable would link the unprofiled one.
    prof_built = styles(Linkage("static")) + ([LinkStyle("shared")] if profiled_shared else [])
    prof_linkage = Linkage("any") if profiled_shared and LinkStyle("shared") in linked else Linkage("static")

    # The unprofiled variants include the splice variants of every variant,
    # profiled or not.
    unprof_styles = {s: True for s in linked}
    for style in linked + prof_built:
        unprof_styles.setdefault(_splice_variant_style(ctx, style), False)
    prof_linked = styles(prof_linkage)

    return {
        False: _Variants(
            styles = unprof_styles,
            linkage = preferred_linkage,
            # When the shared variant and the static style that executables
            # use are both built, they come from one -dynamic-too compile
            # instead of two independent ones (see _dynamic_view).
            shared_from_static = consumed_static_link_style in unprof_styles and LinkStyle("shared") in unprof_styles,
        ),
        True: _Variants(
            styles = {s: s in prof_linked for s in prof_built},
            linkage = prof_linkage,
            # The profiled shared variant comes from the profiled static
            # compile in the same way, but only when the library's
            # preferred_linkage offers the static style that executables
            # use. A library that is only linked shared still builds
            # profiled archives, but usually nothing links them. So its
            # profiled shared variant has a compile of its own, which avoids
            # generating static code that nothing uses.
            shared_from_static = profiled_shared and consumed_static_link_style in linked,
        ),
    }

def haskell_library_impl(ctx: AnalysisContext) -> list[Provider]:
    preferred_linkage = _attr_preferred_linkage(ctx)
    if ctx.attrs.enable_profiling and preferred_linkage == Linkage("any"):
        preferred_linkage = Linkage("static")

    # Get haskell and native link infos from all deps (but not internal_deps,
    # whose objects are the library's own)
    hlis = attr_deps_haskell_link_infos_sans_template_deps(ctx)
    nlis = attr_deps_merged_link_infos(ctx, ctx.attrs.deps)
    shared_library_infos = attr_deps_shared_library_infos(ctx)

    solibs = {}
    prof_solibs = {}
    link_infos = {}
    prof_link_infos = {}
    hlib_infos = {}
    hlib_compiled = {}
    hlink_infos = {}
    prof_hlib_infos = {}
    prof_hlink_infos = {}
    indexing_tsets = {}
    sub_targets = {}

    libname = haskell_library_name(ctx.label)
    pkgname = ctx.attrs.unit_id or haskell_library_unit_id(ctx.label)

    native_libs = _named_native_libs(ctx, _native_libs(ctx))

    # The static link style that a statically-linked consumer actually
    # uses: "static", unless the toolchain's code is always
    # position-independent (macOS), when it's "static_pic".
    pic_behavior = ctx.attrs._cxx_toolchain[CxxToolchainInfo].pic_behavior
    consumed_static_link_style = legacy_output_style_to_link_style(
        process_output_style_for_pic_behavior(LibOutputStyle("archive"), pic_behavior),
    )
    variants_of = _library_variants(ctx, preferred_linkage, consumed_static_link_style)
    profiled_shared = ctx.attrs._haskell_toolchain[HaskellToolchainInfo].profiled_shared

    # Records one variant's outputs in the dicts above. A variant that the
    # library builds only to be a splice variant has a package, for its
    # dependents' splice variants to compile against, but nothing links it,
    # so it has no link infos, shared libraries or sub-target.
    def record(link_style: LinkStyle, enable_profiling: bool, hlib_build_out: HaskellLibBuildOutput):
        hlib = hlib_build_out.hlib
        splice_only = not variants_of[enable_profiling].styles[link_style]
        if not splice_only:
            (prof_solibs if enable_profiling else solibs).update(hlib_build_out.library.solibs)
        compiled = hlib_build_out.library.compiled
        libs = hlib_build_out.library.libs

        if enable_profiling:
            prof_hlib_infos[link_style] = hlib
            prof_hlink_infos[link_style] = ctx.actions.tset(
                HaskellLibraryInfoTSet,
                value = hlib,
                children = [li.prof_info[link_style] for li in hlis],
            )
            if not splice_only:
                prof_link_infos[link_style] = hlib_build_out.library.link_infos
        else:
            hlib_infos[link_style] = hlib
            hlib_compiled[link_style] = compiled
            hlink_infos[link_style] = ctx.actions.tset(
                HaskellLibraryInfoTSet,
                value = hlib,
                children = [li.info[link_style] for li in hlis],
            )
            if not splice_only:
                link_infos[link_style] = hlib_build_out.library.link_infos

        # Build the indices and create subtargets only once, with profiling
        # enabled or disabled based on what was set in the library's
        # target.
        if ctx.attrs.enable_profiling == enable_profiling and not splice_only:
            if compiled.hie != None:
                tset = derive_indexing_tset(
                    ctx.actions,
                    link_style,
                    compiled.hie,
                    attr_deps(ctx),
                )
                indexing_tsets[link_style] = tset

            sub_targets[link_style.value.replace("_", "-")] = [
                DefaultInfo(
                    default_outputs = libs,
                )
            ]

    compiles = {}

    def compile_variant(link_style: LinkStyle, enable_profiling: bool, dynamic_from: [CompileResultInfo, None]) -> CompileResultInfo:
        key = (link_style, enable_profiling)
        if key not in compiles:
            compiles[key] = (compile_per_module if compiles_per_module(ctx) else compile)(
                ctx,
                link_style,
                enable_profiling = enable_profiling,
                pkgname = pkgname,
                dynamic_too = variants_of[enable_profiling].shared_from_static and link_style == consumed_static_link_style,
                dynamic_from = dynamic_from,
            )
        return compiles[key]

    # Each variant is built after its splice variant, so the shared variant
    # first.
    variants = (
        [(False, s) for s in variants_of[False].styles if s == LinkStyle("shared")] +
        [(False, s) for s in variants_of[False].styles if s != LinkStyle("shared")] +
        [(True, s) for s in variants_of[True].styles]
    )
    # The libraries of the non-profiled variants, by style.
    libraries = {}
    for enable_profiling, link_style in variants:
        splice_style = _splice_variant_style(ctx, link_style)
        compile_style = link_style
        if variants_of[enable_profiling].shared_from_static and link_style == LinkStyle("shared"):
            compile_style = consumed_static_link_style

        # A profiled compile can't make the dynamic objects that its splices
        # load, so it takes them from the compile of its splice variant (see
        # `dynamic_from` on compile), which is built already.
        dynamic_from = libraries[_splice_variant_style(ctx, compile_style)].compiled if enable_profiling else None
        compiled = compile_variant(compile_style, enable_profiling, dynamic_from)
        if compile_style != link_style:
            compiled = _dynamic_view(compiled)

        # A profiled shared library is linked with the profiled libraries of
        # its dependencies.
        link_deps = attr_deps_profiling_link_infos(ctx, ctx.attrs.deps) if enable_profiling else nlis
        library = _link_library(ctx, libname, link_deps, link_style, enable_profiling, compiled)
        if not enable_profiling:
            libraries[link_style] = library

        record(link_style, enable_profiling, _register_library(
            ctx,
            libname,
            pkgname,
            hlis = hlis,
            enable_profiling = enable_profiling,
            native_libs = native_libs,
            library = library,
            splice_variant = libraries[splice_style],
        ))

    link_style = cxx_toolchain_link_style(ctx)
    output_style = get_lib_output_style(
        to_link_strategy(link_style),
        preferred_linkage,
        pic_behavior,
    )
    shared_libs = create_shared_libraries(ctx, solibs)

    # TODO: The Haskell rules use the legacy LinkStyle type for two different
    # things, where the rest of the prelude uses two types:
    #
    #  * For a library, a LinkStyle names a variant, which is the kind of
    #    library that the variant produces. That should be a LibOutputStyle:
    #    "static" is an "archive", "static_pic" is a "pic_archive" and
    #    "shared" is a "shared_lib". The dicts of a library's variants, and
    #    the providers that are keyed by variant, would then be keyed by
    #    LibOutputStyle.
    #
    #  * For a binary, its link_style is how it is linked. That should be a
    #    LinkStrategy.
    #
    # Until then, the rules convert between LinkStyle and the newer types
    # where they meet the rest of the prelude, as here. actual_link_style is
    # the variant of this library that a link with the C++ toolchain's
    # default link strategy uses. The library's default output, its haddock,
    # its advice validations and its interfaces and diagnostics.txt
    # sub-targets all come from that variant.
    actual_link_style = legacy_output_style_to_link_style(output_style)

    # The link info for this library as a dependency of a non-Haskell target
    # (a cxx_binary(), say). When the library is profiled and that target
    # links it shared, there is no profiled shared library (its linkage is
    # "static", which has no shared variants), so it gets the non-profiled
    # one. A profiled Haskell link uses prof_merged_link_info, which never
    # does.
    default_link_infos = link_infos
    if ctx.attrs.enable_profiling:
        default_link_infos = dict(prof_link_infos)
        if LinkStyle("shared") in link_infos:
            default_link_infos[LinkStyle("shared")] = link_infos[LinkStyle("shared")]
    merged_link_info = create_merged_link_info(
        ctx,
        pic_behavior = pic_behavior,
        link_infos = {_to_lib_output_style(s): v for s, v in default_link_infos.items()},
        preferred_linkage = preferred_linkage,
        # Haskell code may refer to the code of any library below it (through
        # inlining), so the libraries it depends on are linked with it, but
        # not those that are part of it (its internal_deps, in its archive or
        # linked into its shared library).
        exported_deps = _exported_link_infos(ctx, enable_profiling = ctx.attrs.enable_profiling),
    )

    prof_merged_link_info = create_merged_link_info(
        ctx,
        pic_behavior = pic_behavior,
        link_infos = {_to_lib_output_style(s): v for s, v in prof_link_infos.items()},
        # The profiled archive for a static link strategy, and the profiled
        # shared library, if there is one, for a shared one (see
        # _library_variants).
        preferred_linkage = variants_of[True].linkage,
        exported_deps = _exported_link_infos(ctx, enable_profiling = True),
    )

    linkable_graph = create_linkable_graph(
        ctx,
        node = create_linkable_graph_node(
            ctx,
            linkable_node = create_linkable_node(
                ctx = ctx,
                preferred_linkage = preferred_linkage,
                exported_deps = ctx.attrs.deps,
                link_infos = {_to_lib_output_style(s): v for s, v in link_infos.items()},
                shared_libs = shared_libs,
                # TODO(cjhopman): this should be set to non-None
                default_soname = None,
            ),
        ),
        deps = ctx.attrs.deps,
    )

    default_output = libraries[actual_link_style].libs

    inherited_pp_info = cxx_inherited_preprocessor_infos(attr_deps(ctx))

    # We would like to expose the generated _stub.h headers to C++
    # compilations, but it's hard to do that without overbuilding. Which
    # link_style should we pick below? If we pick a different link_style from
    # the one being used by the root rule, we'll end up building all the
    # Haskell libraries multiple times.
    #
    #    pp = [CPreprocessor(
    #        args =
    #            flatten([["-isystem", dir] for dir in hlib_infos[actual_link_style].stub_dirs]),
    #    )]
    pp = []

    # The interfaces of the default output's compile, and its messages when
    # it is compiled per-module.
    sub_targets["interfaces"] = [DefaultInfo(default_output = hlib_compiled[actual_link_style].hi)]
    sub_targets["repl"] = _repl(ctx, pkgname, native_libs)
    if hlib_compiled[actual_link_style].modules != None:
        sub_targets["diagnostics.txt"] = [DefaultInfo(default_output = _diagnostics(ctx, hlib_compiled[actual_link_style]))]

    providers = [
        DefaultInfo(
            default_outputs = default_output,
            sub_targets = sub_targets,
        ),
        HaskellLibraryProvider(
            lib = hlib_infos,
            prof_lib = prof_hlib_infos,
        ),
        HaskellLinkInfo(
            info = hlink_infos,
            prof_info = prof_hlink_infos,
        ),
        merged_link_info,
        HaskellProfLinkInfo(
            prof_infos = prof_merged_link_info,
            prof_shared_libs = merge_shared_libraries(
                ctx.actions,
                create_shared_libraries(ctx, prof_solibs),
                [_prof_shared_libs(d) for d in ctx.attrs.deps if SharedLibraryInfo in d],
            ) if profiled_shared else None,
        ),
        linkable_graph,
        cxx_merge_cpreprocessors(ctx.actions, pp, inherited_pp_info),
        merge_shared_libraries(
            ctx.actions,
            shared_libs,
            shared_library_infos,
        ),
        haskell_haddock_lib(ctx, pkgname, actual_link_style, hlib_compiled[actual_link_style]),
    ]

    if indexing_tsets:
        providers.append(HaskellIndexInfo(info = indexing_tsets))

    # TODO(cjhopman): This code is for templ_vars is duplicated from cxx_library
    templ_vars = {}

    # Add in ldflag macros.
    for link_style in (LinkStyle("static"), LinkStyle("static_pic")):
        name = "ldflags-" + link_style.value.replace("_", "-")
        args = cmd_args()
        linker_info = ctx.attrs._cxx_toolchain[CxxToolchainInfo].linker_info
        args.add(linker_info.linker_flags)
        args.add(
            unpack_link_args(
                get_link_args_for_strategy(
                    ctx.actions,
                    ctx.label,
                    linker_info,
                    [merged_link_info],
                    to_link_strategy(link_style),
                    prefer_stripped = False,
                    transformation_spec_context = None,
                ),
            )
        )
        templ_vars[name] = args

    # TODO(T110378127): To implement `$(ldflags-shared ...)` properly, we'd need
    # to setup a symink tree rule for all transitive shared libs.  Since this
    # currently would be pretty costly (O(N^2)?), and since it's not that
    # commonly used anyway, just use `static-pic` instead.  Longer-term, once
    # v1 is gone, macros that use `$(ldflags-shared ...)` (e.g. Haskell's
    # hsc2hs) can move to a v2 rules-based API to avoid needing this macro.
    templ_vars["ldflags-shared"] = templ_vars["ldflags-static-pic"]

    providers.append(TemplatePlaceholderInfo(keyed_variables = templ_vars))

    providers.append(merge_link_group_lib_info(deps = attr_deps(ctx)))
    providers += advice_validations(hlib_compiled[actual_link_style])

    return providers

# TODO: `link_style` names a variant of the target, so it should be a
# LibOutputStyle, and so should the keys of HaskellIndexInfo's dict (see the
# TODO about LinkStyle in haskell_library_impl).
def derive_indexing_tset(actions: AnalysisActions, link_style: LinkStyle, value: Artifact | None, children: list[Dependency]) -> HaskellIndexingTSet:
    index_children = []
    for dep in children:
        li = dep.get(HaskellIndexInfo)
        if li:
            if link_style in li.info:
                index_children.append(li.info[link_style])

    return actions.tset(
        HaskellIndexingTSet,
        value = value,
        children = index_children,
    )

def _run_tools(ctx: AnalysisContext) -> list[Artifact]:
    return [t[DefaultInfo].default_outputs[0] for t in ctx.attrs.run_tool_depends]

# Write a wrapper script that sets up the binary's environment and then runs
# it, as `cabal run` does. The script sets the environment variables for the
# rule's data_dirs, and puts the directories of its run_tool_depends at the
# front of PATH.
#
# The script refers to the data directories, the tools and the binary by
# paths relative to its own location, and turns them into absolute paths when
# it runs. That way they don't depend on where buck-out is, and they keep
# working if the binary is started from another directory (a test run by
# run_in_cwd, say) or changes directory itself.
def _run_wrapper(ctx: AnalysisContext, binary: Artifact) -> Artifact:
    # At a fixed path: it finds the data dirs by paths relative to its own.
    script = ctx.actions.declare_output(binary.basename + "-run", has_content_based_path = False)
    tools = _run_tools(ctx)
    ctx.actions.write(
        script,
        cmd_args(
            "#!/bin/sh",
            'here=$(cd "$(dirname "$0")" && pwd)',
            [
                cmd_args("export ", name, '="$here/', dir, '"', delimiter = "")
                for name, dir in data_dirs_env(ctx).items()
            ],
            cmd_args(
                'export PATH="',
                [cmd_args("$here/", cmd_args(t, parent = 1), ":", delimiter = "") for t in tools],
                '$PATH"',
                delimiter = "",
            ) if tools else [],
            cmd_args('exec "$here/', binary, '" "$@"', delimiter = ""),
            relative_to = (script, 1),
        ),
        is_executable = True,
    )
    return script

def haskell_binary_impl(ctx: AnalysisContext) -> list[Provider]:
    enable_profiling = ctx.attrs.enable_profiling

    # Decide what kind of linking we're doing

    link_style = attr_link_style(ctx)

    # Link Groups
    link_group_info = get_link_group_info(
        ctx,
        filter_and_map_idx(LinkableGraph, attr_deps(ctx)),
        to_link_strategy(link_style),
    )

    haskell_toolchain = ctx.attrs._haskell_toolchain[HaskellToolchainInfo]
    pic_behavior = get_cxx_toolchain_info(ctx).pic_behavior

    # Without profiled shared libraries, a profiled binary can only be
    # linked statically.
    if enable_profiling and link_style == LinkStyle("shared") and not haskell_toolchain.profiled_shared:
        link_style = LinkStyle("static")

    link_style = LinkStyle(
        process_link_strategy_for_pic_behavior(to_link_strategy(link_style), pic_behavior).value
    )

    compile_fn = compile_per_module if compiles_per_module(ctx) else compile

    # A profiled compile of a binary takes the dynamic objects that its
    # splices load from its splice variant's compile, as a library's does
    # (see `dynamic_from` on `compile`). A binary has no such compile
    # otherwise, so we make one.
    dynamic_from = None
    if enable_profiling:
        dynamic_from = compile_fn(ctx, _splice_variant_style(ctx, link_style), enable_profiling = False)

    compiled = compile_fn(
        ctx,
        link_style,
        enable_profiling = enable_profiling,
        dynamic_from = dynamic_from,
    )

    # At a fixed path: it finds its shared libraries by paths relative to its
    # own, which are worked out before it is linked.
    output = ctx.actions.declare_output(ctx.attrs.exe_name or ctx.attrs.name, has_content_based_path = False)
    link = cmd_args(
        [haskell_toolchain.compiler] + ["-o", output.as_output()] + [haskell_toolchain.linker_flags] + [ctx.attrs.linker_flags],
        hidden = compiled.stubs,
    )

    # Without this, GHC will link the non-profiled RTS which leads to
    # duplicate symbols. We already do this at compile-time in
    # compile.bzl:compile_args.
    if enable_profiling:
        link.add("-prof")

    # Without this, GHC links its static RTS into a binary whose
    # Haskell libraries are shared, and the linker discards whatever
    # parts of it the binary itself doesn't use - but the shared
    # libraries need them too, since they aren't linked against an RTS
    # themselfs (which RTS - threaded or not - is only decided here).
    # With it, GHC links the correct shared RTS instead.
    if link_style == LinkStyle("shared"):
        link.add("-dynamic")

    link_args = cmd_args("-package-env=-")

    # By default GHC links the rts, ghc-internal and base packages of its
    # own package database. When a dependency provides the RTS (is_rts), the
    # link passes -no-auto-link-packages, and the RTS's package database and
    # -package-id, so that GHC links that RTS in place of its own. The
    # RTS's files are inputs of the link, because GHC reads them. Other
    # packages, including ghc-internal and base, are linked as the
    # dependencies' link infos say, so the link doesn't need their package
    # databases.
    rts = {
        lib.id: lib
        for lib in dependency_libs(ctx, link_style, enable_profiling).traverse()
        if lib.is_rts
    }.values()
    if len(rts) > 1:
        fail("{}: more than one RTS among the dependencies: {}".format(ctx.label, ", ".join([lib.id for lib in rts])))
    if rts:
        link_args.add(
            "-no-auto-link-packages",
            cmd_args("-package-db", rts[0].db),
            cmd_args("-package-id", rts[0].id, hidden = rts[0].libs),
        )

    osuf, _hisuf = output_extensions(link_style, enable_profiling)

    objfiles = _srcs_to_objfiles(ctx, compiled.objects, osuf)
    link_args.add(objfiles)

    indexing_tsets = {}
    if compiled.hie != None:
        tset = derive_indexing_tset(ctx.actions, link_style, compiled.hie, attr_deps(ctx))
        indexing_tsets[link_style] = tset

    slis = []
    for lib in attr_deps(ctx):
        if lib.get(SharedLibraryInfo) != None:
            slis.append(_prof_shared_libs(lib) if enable_profiling else lib[SharedLibraryInfo])
    shlib_info = merge_shared_libraries(
        ctx.actions,
        deps = slis,
    )

    sos = []

    link_strategy = to_link_strategy(link_style)
    if link_group_info != None:
        own_binary_link_flags = []
        auto_link_groups = {}
        link_group_libs = {}
        link_deps = linkables(attr_deps(ctx))
        reduced_linkable_graph = reduce_linkable_graph(link_group_info.graph)
        linkable_graph_node_map = reduced_linkable_graph.nodes
        link_group_preferred_linkage = get_link_group_preferred_linkage(link_group_info.groups.values())

        # If we're using auto-link-groups, where we generate the link group links
        # in the prelude, the link group map will give us the link group libs.
        # Otherwise, pull them from the `LinkGroupLibInfo` provider from out deps.
        auto_link_group_specs = get_auto_link_group_specs(ctx, link_group_info)
        executable_deps = [d.linkable_graph.nodes.value.label for d in link_deps if d.linkable_graph != None]
        public_nodes = get_public_link_group_nodes(
            linkable_graph_node_map,
            link_group_info.mappings,
            executable_deps,
            None,
        )
        if auto_link_group_specs != None:
            linked_link_groups = create_link_groups(
                ctx = ctx,
                link_strategy = link_strategy,
                linkable_graph = reduced_linkable_graph,
                link_group_mappings = link_group_info.mappings,
                link_group_preferred_linkage = link_group_preferred_linkage,
                executable_deps = executable_deps,
                link_group_specs = auto_link_group_specs,
                public_nodes = public_nodes,
            )
            for name, linked_link_group in linked_link_groups.libs.items():
                auto_link_groups[name] = linked_link_group.artifact
                if linked_link_group.library != None:
                    link_group_libs[name] = linked_link_group.library
            own_binary_link_flags += linked_link_groups.symbol_ldflags

        else:
            # NOTE(agallagher): We don't use version scripts and linker scripts
            # for non-auto-link-group flow, as it's note clear it's useful (e.g.
            # it's mainly for supporting dlopen-enabled libs and extensions).
            link_group_libs = gather_link_group_libs(
                children = [d.link_group_lib_info for d in link_deps],
            )

        link_group_relevant_roots = find_relevant_roots(
            linkable_graph_node_map = linkable_graph_node_map,
            link_group_mappings = link_group_info.mappings,
            roots = get_dedupped_roots_from_groups(link_group_info.groups.values()),
        )

        roots = set(
            [d.linkable_graph.nodes.value.label for d in link_deps if d.linkable_graph != None] + link_group_relevant_roots,
        )
        is_executable_link = True
        pic_behavior = PicBehavior("supported")
        exec_linkables = collect_linkables(
            reduced_linkable_graph,
            is_executable_link,
            link_strategy,
            link_group_preferred_linkage,
            pic_behavior,
            roots,
        )
        build_context = BuildLinkGroupsContext(
            public_nodes = public_nodes,
            linkable_graph = reduced_linkable_graph,
            link_groups = link_group_info.groups,
            link_group_mappings = link_group_info.mappings,
            link_group_preferred_linkage = link_group_preferred_linkage,
            link_strategy = link_strategy,
            pic_behavior = pic_behavior,
            link_group_libs = {name: (lib.label, lib.shared_link_infos) for name, lib in link_group_libs.items()},
            prefer_stripped = False,
            prefer_optimized = False,
        )
        labels_to_links = get_filtered_labels_to_links_map(
            link_group = None,
            linkables = exec_linkables,
            is_executable_link = True,
            build_context = build_context,
            force_static_follows_dependents = True,
        )

        # NOTE: Our Haskell DLL support impl currently links transitive haskell
        # deps needed by DLLs which get linked into the main executable as link-
        # whole.  To emulate this, we mark Haskell rules with a special label
        # and traverse this to find all the nodes we need to link whole.
        public_nodes = []
        if ctx.attrs.link_group_public_deps_label != None:
            public_nodes = get_transitive_deps_matching_labels(
                linkable_graph_node_map = linkable_graph_node_map,
                label = ctx.attrs.link_group_public_deps_label,
                roots = link_group_relevant_roots,
            )

        link_infos = []
        link_infos.append(
            LinkInfo(
                pre_flags = own_binary_link_flags,
            ),
        )
        link_infos.extend(get_filtered_links(labels_to_links.map, set(public_nodes)))
        infos = LinkArgs(infos = link_infos)

        link_group_ctx = LinkGroupContext(
            link_group_mappings = link_group_info.mappings,
            link_group_libs = link_group_libs,
            link_group_preferred_linkage = link_group_preferred_linkage,
            labels_to_links_map = labels_to_links.map,
            targets_consumed_by_link_groups = {},
        )

        for shared_lib in traverse_shared_library_info(shlib_info, transformation_provider = None):
            label = shared_lib.label
            if is_link_group_shlib(label, link_group_ctx):
                sos.append(shared_lib)

        # When there are no matches for a pattern based link group,
        # `link_group_mappings` will not have an entry associated with the lib.
        for _name, link_group_lib in link_group_libs.items():
            sos.extend(link_group_lib.shared_libs.libraries)

    else:
        nlis = []
        for lib in attr_deps(ctx):
            if enable_profiling:
                hli = lib.get(HaskellProfLinkInfo)
                if hli != None:
                    nlis.append(hli.prof_infos)
                    continue
            li = lib.get(MergedLinkInfo)
            if li != None:
                nlis.append(li)
        sos.extend(traverse_shared_library_info(shlib_info, transformation_provider = None))
        cxx_toolchain = ctx.attrs._cxx_toolchain[CxxToolchainInfo]
        infos = get_link_args_for_strategy(
            ctx.actions,
            ctx.label,
            cxx_toolchain.linker_info,
            nlis,
            to_link_strategy(link_style),
            prefer_stripped = False,
            transformation_spec_context = None,
        )

    # `link_ordering = "topological"`, not the default `"preorder"`: this
    # migration hands raw static-archive paths straight to the linker
    # (unlike a plain Cabal/GHC `-package`-based link, which computes
    # correct archive order itself from the package DB). buck2's own
    # LinkOrdering docs (prelude/linking/link_info.bzl) describe exactly
    # what a single left-to-right `ld` pass needs here: "topological sort,
    # such that nodes are listed after all nodes that have them as
    # descendants" - i.e. a shared descendant (e.g. `primitive`, needed by
    # both `fb-util` and `vector`, two independent direct deps of the same
    # binary) is positioned after *every* consumer that needs it, not just
    # whichever one's subtree the default preorder-with-first-occurrence-
    # wins traversal happens to reach first (which, for two *independent*
    # siblings that share a transitive dependency, has no way to know the
    # *other* sibling needs it too - producing "undefined reference" even
    # though the defining archive is genuinely present on the command
    # line, just too early for the second consumer). This is a real,
    # first-class ordering mode already implemented in buck2's own tset
    # machinery - not a workaround - haskell_binary_impl here just never
    # requested it, always taking the `unpack_link_args` default.
    link_args.add(cmd_args(unpack_link_args(infos, link_ordering = LinkOrdering("topological")), format = "-optl={}"))

    link.add(
        at_argfile(
            actions = ctx.actions,
            name = "args.haskell_link_argsfile",
            args = link_args,
            allow_args = True,
        )
    )

    symlink_dir = None
    if link_style == LinkStyle("shared") or link_group_info != None:
        # Built *before* the link action below (not after, as this used to
        # be) so its real, build-time-valid path can be passed to the linker
        # as `-rpath-link` right now - see the comment on that flag below for
        # why this reordering is load-bearing, not cosmetic.
        sos_dir = "__{}__shared_libs_symlink_tree".format(ctx.attrs.name)
        symlink_dir = create_shlib_symlink_tree(
            actions = ctx.actions,
            out = sos_dir,
            shared_libs = sos,
        )
        linker_type = get_cxx_toolchain_info(ctx).linker_info.type
        rpath_ref = get_rpath_origin(linker_type)
        rpath_ldflag = "-Wl,{}/{}".format(rpath_ref, sos_dir)
        is_gnu_linker = linker_type == LinkerType("gnu")

        # `--disable-new-dtags`: without it, GNU ld's default emits the
        # modern DT_RUNPATH tag for `-rpath`, which the dynamic loader only
        # consults when resolving *this object's own* direct NEEDED entries
        # - it is deliberately not inherited by anything loaded as a result
        # of it. That's invisible for a single-hop native shared dependency
        # (executable -> core.so -> rts.so: core.so's own link already
        # embeds a direct reference to rts.so, so the executable's runpath
        # is never even needed for that hop) but breaks a multi-hop chain
        # like executable -> db.so -> rocksdb.so -> storage.so: none of
        # db.so/rocksdb.so carry any rpath of their own (nothing in this
        # migration's cxx_library()/haskell_library() link steps sets one),
        # so once the executable's own DT_RUNPATH resolves db.so, nothing
        # is left to tell the loader where storage.so lives when resolving
        # *rocksdb.so's* NEEDED entries - "cannot open shared object file"
        # at process startup despite the .so genuinely being right there in
        # the symlink tree that got built. The legacy DT_RPATH tag doesn't
        # have this limitation: the loader folds every RPATH it encounters
        # into one global search list used for the *whole* transitive
        # resolution, not just the object that carries it - exactly what a
        # dependency chain of arbitrary depth needs, without requiring every
        # library along the way to separately carry its own rpath.
        # (GNU ld only: Mach-O has no such distinction.)
        if is_gnu_linker:
            link.add("-optl", "-Wl,--disable-new-dtags")
        link.add("-optl", "-Wl,-rpath", "-optl", rpath_ldflag)

        # `-rpath` (above) only takes effect once the *finished binary* runs
        # - it's a token ($ORIGIN/...) baked into the ELF's DT_RUNPATH,
        # meaningless to the linker invoked *right now* to produce that
        # binary, since there's no running process yet for $ORIGIN to refer
        # to. That's invisible for a single-hop shared dependency (e.g. this
        # binary -> rts.so directly): buck2's normal cxx linking machinery
        # already emits a direct, real `-L<dir> -l<name>` for anything in
        # `nlis` above, which the build-time linker can resolve on its own.
        # It breaks down for a *multi-hop* native shared-library chain (e.g.
        # this binary -> db.so -> rocksdb.so -> storage.so, where storage
        # is only ever a dependency-of-a-dependency, never listed directly
        # in any Haskell target's own `deps`): the linker, while resolving
        # rocksdb.so's own DT_NEEDED entry on storage.so to check whether it
        # actually provides the symbols db.so's own code references, has no
        # real, existing-right-now path to look in, and conservatively
        # reports those symbols undefined rather than assuming they'd
        # resolve at runtime. `-rpath-link` is the link-time-only counterpart
        # to `-rpath`: same directory, but as a real path valid *now*, purely
        # a search hint for the linker's own transitive-NEEDED resolution -
        # it doesn't get embedded in the output at all. Passing both this and
        # the $ORIGIN-relative `-rpath` fixes multi-hop native shared
        # dependencies generally, without needing to know in advance whether
        # any given target's dependency graph actually has one.
        #
        # (GNU ld only: Apple's ld doesn't resolve a dependency's own
        # dependencies at link time.)
        if is_gnu_linker:
            link.add("-optl", cmd_args("-Wl,-rpath-link,", symlink_dir, delimiter = ""))

    # GHC links with the C toolchain's linker, so a link is as heavy as one of
    # its own.
    ctx.actions.run(
        in_build_env(link, haskell_toolchain.link_env),
        category = "haskell_link",
        weight = get_cxx_toolchain_info(ctx).linker_info.link_weight,
    )

    if symlink_dir != None:
        run = cmd_args(output, hidden = symlink_dir)
    else:
        run = cmd_args(output)

    # With data_dirs or run_tool_depends, `buck2 run` and tests go through
    # the wrapper script. The original command, the data directories and the
    # tools are hidden inputs, so that they (and the symlink_dir of shared
    # libraries) are materialized too.
    if ctx.attrs.data_dirs or ctx.attrs.run_tool_depends:
        run = cmd_args(
            _run_wrapper(ctx, output),
            hidden = [run, data_dirs_env(ctx).values(), [t.get(RunInfo) or t[DefaultInfo].default_outputs for t in ctx.attrs.run_tool_depends]],
        )

    providers = [
        DefaultInfo(
            default_output = output,
            sub_targets = {"interfaces": [DefaultInfo(default_output = compiled.hi)], "repl": _repl(ctx, haskell_library_unit_id(ctx.label), _named_native_libs(ctx, _native_libs(ctx)))} | (
                {"diagnostics.txt": [DefaultInfo(default_output = _diagnostics(ctx, compiled))]} if compiled.modules != None else {}
            ),
        ),
        RunInfo(args = run),
    ] + advice_validations(compiled)

    if indexing_tsets:
        providers.append(HaskellIndexInfo(info = indexing_tsets))

    return providers

# Note [Link styles and profiling]
# ~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
#
# The big picture
# ---------------
#
# Haskell code can be linked in three styles:
#
#   static      archives (.a) of ordinary code
#   static_pic  archives of position-independent code
#   shared      shared libraries (.so, .dylib)
#
# and, independently, profiled or not. So there are six variants of a
# library: static, static_pic and shared, unprofiled and profiled.
#
# The profiled shared variant needs GHC 9.12 or later, and is enabled
# by the toolchain's profiled_shared option. (equivalently, Cabal has
# an --enable-profiling-shared flag). When profiled_shared is false,
# profiled code can only be linked statically, and there are five
# variants.
#
# Two parties decide how a library is linked, separately:
#
#  * The library, by its preferred_linkage, decides which variants it offers.
#    It can't know how the executables that use it will be linked: a target
#    is analysed apart from the targets that depend on it, and all it sees of
#    them is its configuration.
#
#  * The executable, by its link_style, decides which variant it asks for.
#
# Where the two disagree, buck2 lets the library win: for each library, the
# variant an executable gets is get_lib_output_style(link strategy,
# preferred_linkage), in prelude/linking/link_info.bzl. In particular, a
# library whose preferred_linkage is "shared" is linked shared whatever the
# executable asks for.
#
# Without profiled shared libraries, profiling breaks that rule, because a
# profiled executable can't link a shared library: to it, every library is
# linked statically. The rest of this Note is about how each side does its
# part, and how profiling and Template Haskell fit in.
#
# What a library offers
# ---------------------
#
# haskell_library_impl declares the actions for each variant it offers. For
# each, it compiles the library's modules, registers the package in a package
# database of its own (for compiling against it), and makes the library
# itself (an archive, or a shared library). buck2 only runs the actions whose
# outputs are demanded, so it costs nothing extra to offer all the variants.
#
#  * The unprofiled variants are those of its preferred_linkage
#    (get_output_styles_for_linkage):
#
#      "any"     static, static_pic, shared
#      "static"  static, static_pic
#      "shared"  static_pic, shared
#
#  * The profiled variants are static and static_pic, whatever its
#    preferred_linkage (see _library_variants). With profiled_shared, there is a
#    profiled shared variant too. When the preferred_linkage offers the
#    static style, the profiled shared variant is made from the profiled
#    static variant's compile, with -dynamic-too, as the unprofiled shared
#    variant is made from the unprofiled static one (see below). Otherwise
#    it has a compile of its own. Its library is named as GHC names one,
#    lib<name>_p.so, so that its soname differs from the unprofiled
#    library's.
#
# What it offers is described by these providers:
#
#  * HaskellLinkInfo: the package of each variant, with those of its
#    dependencies, by link style: `info` for the unprofiled variants and
#    `prof_info` for the profiled ones. This is what a compile against the
#    library uses.
#
#  * MergedLinkInfo: how to link the library and its dependencies, for each
#    link strategy, by the get_lib_output_style table. This is what an
#    unprofiled link uses, and what any non-Haskell target that depends on the
#    library uses (a cxx_binary, say).
#
#  * HaskellProfLinkInfo: the same for a profiled link
#    (prof_merged_link_info). It gives the profiled archive of the link's
#    style to a static link strategy, whatever the library's
#    preferred_linkage. With profiled shared libraries, it gives the
#    profiled shared library to a shared link strategy when the library
#    has an unprofiled shared variant of its own, and its
#    prof_shared_libs are the shared libraries that a profiled executable
#    linked that way loads. Otherwise it gives the profiled archive to every
#    link strategy. It never gives an unprofiled shared library,
#    because one linked into a profiled executable fails at runtime.
#
# A library can itself have enable_profiling = True. Then its "any" linkage
# becomes "static", and its MergedLinkInfo is that of its profiled variants,
# for a non-Haskell target to link. Such a target may still link it shared, so
# its MergedLinkInfo also offers the unprofiled shared library, where there is
# one (default_link_infos).
#
# What an executable asks for
# ---------------------------
#
# haskell_binary_impl takes its link_style from the attribute, or else from the
# C++ toolchain's default, and then adjusts it:
#
#  * If profiled_shared is false, a profiled executable asking for
#    "shared" is linked "static".
#
#  * Where all code is position-independent (macOS: the toolchain's
#    pic_behavior is "always_enabled"), "static" is "static_pic".
#
# It then uses that link style twice, with the libraries it depends on:
#
#  1. To compile its own modules against them. It asks each for the package of
#     that link style (info[link_style], or prof_info[link_style] when
#     profiled), so each library must offer a variant of that style.
#
#  2. To link them. An unprofiled executable takes each library's
#     MergedLinkInfo for its link strategy, and so gets whatever variant the
#     get_lib_output_style table picks; a profiled one takes each library's
#     HaskellProfLinkInfo, and so gets the profiled archive of its style.
#
# Template Haskell
# ----------------
#
# GHC runs a Template Haskell splice in its own process, by loading the code
# the splice uses: the modules it uses of the libraries the module depends on,
# and of the module's own library. GHC loads code the way that it was itself
# linked (GHC calls this its "host way"). A GHC linked statically loads
# archives, and the ordinary .hi interfaces that go with them: any
# non-profiled static variant will do. A GHC linked dynamically
# (haskell_toolchain.dynamic_ghc, which is how GHC is normally installed)
# loads shared libraries, and the .dyn_hi interfaces that go with them. It
# can also load a non-profiled archive, with GHC's own runtime linker, but we
# don't rely on that. No GHC can load profiled code.
#
# For each variant of a library, its splice variant is the variant whose code
# GHC loads when a splice in a module compiled against that variant runs the
# library's code. With a dynamic GHC, every variant's splice variant is the
# shared variant. With a static GHC, it is the non-profiled variant of the
# same style, so a non-profiled variant is its own. The library builds a
# splice variant even if it doesn't otherwise offer it, and then nothing links
# it.
#
# A variant's package names its splice variant's interfaces in import-dirs,
# beside its own. With a dynamic GHC, the package's dynamic-library-dirs
# names the shared library's directory (see _register_library). GHC finds
# the shared library there because it has the same name as the variant's own
# library. A static GHC looks in library-dirs, which names only the variant's
# own library, so it doesn't find a profiled variant's splice variant (see
# Known gaps below).
#
# When the shared variant and the static style that executables use
# (consumed_static_link_style: "static", or "static_pic" on macOS) are both
# built, we compile the static variant with -dynamic-too (shared_from_static),
# and make the shared variant from the same compile: the shared library is
# linked from the .dyn_o files, and the .dyn_hi files are beside the .hi
# files, in the static variant's own directory.
#
# A splice can also use a module of the same library. GHC then loads that
# module's .dyn_o from the compile's own output directory, where it would be
# if, as with Cabal, both ways were compiled in one place. A profiled compile
# writes only profiled objects, so the .dyn_o of the unprofiled compile that
# made the shared library are copied in before it runs (`dynamic_from` on
# compile).
#
# Examples
# --------
#
# With a dynamic GHC:
#
#  * Libraries "shared", executables "shared": each module is compiled once,
#    the dynamic way. (Offering a static variant as well would make that one
#    compile with -dynamic-too, which costs about as much as two.)
#
#  * Libraries "any" or "static", executables "static": each module is
#    compiled once with -dynamic-too, for both the static and the shared
#    variant. A "static" library's shared variant is only for splices. An
#    executable that compiles per module also compiles each of its own
#    modules with -dynamic-too, because a per-module compile can't tell which
#    modules splices need (see Note [Template Haskell modules] in
#    compile_per_module.bzl). With --make, GHC uses -dynamic-too only for
#    those modules.
#
#  * Either of those, with executables that have enable_profiling = True: the
#    executables compile against their libraries' profiled packages and link
#    their profiled archives, whatever their link_style. The libraries'
#    profiled variants are compiled as well, and registered with their shared
#    variants, which are built already.
#
# Known gaps
# ----------
#
#  * An unprofiled executable whose link_style is "static" fails analysis when
#    a library it depends on doesn't offer static (its preferred_linkage is
#    "shared"): there is no package of that style to compile against. One
#    whose link_style is "static_pic" compiles against the libraries'
#    static_pic packages, but still links their shared libraries.
#
#  * With a static GHC, a profiled module can't use a library's code in a
#    splice, unless it is compiled with -fexternal-interpreter. GHC's
#    internal interpreter looks for the library in the profiled package's
#    library-dirs, which names only the profiled archive, and it can't load
#    profiled code. Cabal puts both archives in one directory. Here a
#    library's package is shared by targets that may or may not use an
#    external interpreter, and the two want different archives under the
#    same name. This is from reading GHC's loader: the tests use a dynamic
#    GHC.

# Note [REPL units]
#
# GHC can load several home units into one session, each from a response
# file of its options given as `-unit @FILE`. GHCi and HLS (through a
# hie-bios "bios" cradle) take a session in that form, and then an edit to
# one home unit shows in the others without a build.
#
# The output of a target's [repl] sub-target is the response file of the target as one
# home unit: its compile flags, with `-this-unit-id` set to its unit id,
# the roots of its sources, and the package dbs and exposure of its
# dependencies, as for a --make compile. The dbs are of the splice variants,
# the variants whose code GHC loads, because GHCi runs code from them and
# HLS runs splices. Building the sub-target builds them.
#
# prelude//haskell/repl.bxl chooses the home units of a session: the
# Haskell targets that own some files, and every Haskell target on a
# dependency path between two of those owners, since GHC needs the home
# units to be closed under dependency. A unit's response file still lists
# the dbs of its dependencies that are home units too. GHC prefers the home
# unit to a package with the same id, so a unit's response file is the
# same whichever units are loaded with it.
#
# GHCi also needs the C code that the unit's code calls. A Haskell library
# loaded as a package brings its own (see Note [Native libraries in
# package dbs]). But a home unit has no package, so its response file
# names its C code itself, with `-l` flags: for the shared libraries of its
# C dependencies, and for a shared library that [repl] links from the C
# code that would otherwise be linked statically (its internal_deps, say),
# since GHCi can't load a static library.
#
# The source roots matter for HLS: it finds a home unit's modules by
# searching them, not among the unit's targets. GHCi in a multi-unit
# session can load and reload, but its prompt can't bring a home unit's
# modules into scope (`:module` is "not supported (yet) in multi-mode").

# Note [Native libraries in package dbs]
#
# A library's shared object needs the shared libraries of its native (C)
# dependencies. They are `DT_NEEDED` entries with no rpath that finds them
# in buck-out. So when GHC's interpreter loads the library, for a splice or
# in GHCi, something must load them first.
#
# So a library's final db names them, as a Cabal-built package names its C
# libraries: in `extra-libraries`, each after the ones it depends on and
# all before the library itself, with their directory in `library-dirs` and
# `dynamic-library-dirs`. The library's own Haskell library is the last
# entry of `extra-libraries` too. GHC's interpreter loads a package's
# `extra-libraries` by path, in that order, and the dynamic loader then
# finds each one already loaded when a later one needs it.
# (`extra-ghci-libraries` would be the wrong field: the interpreter loads it
# instead of `extra-libraries`, not as well.)
#
# No link reads these fields: no link is given the package dbs or -package
# flags of local libraries, which it links from their link infos.
#
# That needs nothing from the environment of the process that loads the
# library, so a module whose splices load native libraries can compile in
# the persistent worker, and HLS can load them too. A home unit of a REPL
# session has no package, so [repl] names the unit's own native libraries
# itself (see Note [REPL units]).
#
# GHC only finds a library named in extra-libraries as libNAME.so, which a
# library's soname needn't be (libver.so.1, say). So the db's directory has
# a link of that form for each library (see _named_native_libs).
#
# In the persistent worker, loaded native libraries are shared by the
# compiles of every target. Two different native libraries with the same
# soname would clash there.

# Note [Prebuilt package dbs]
#
# 1. The problem
#
# A prebuilt library is a package that something other than buck2 built and
# installed: GHC itself, cabal into its store, or Nix. A compile that uses
# one has to be compiled again when the package changes. But the package's
# unit id doesn't always change with it. haskell.nix, for example, leaves
# the id to Cabal's Setup, which makes it from the package's version, flags
# and dependencies, and not from its source. So a package built again from
# a newer commit of the same version has the same id, and so do the
# packages that depend on it. Neither the id nor anything else that the
# rules are given about the package can be relied on to change.
#
# 2. What the rules expect
#
# A prebuilt library's `conf` is its package registration, with absolute
# paths: its import dirs and library dirs are where the package is
# installed, outside the project. The rules expect that what is installed at
# a path never changes, so that a package built again is installed at a new
# path. A Nix store path is like that, and cabal never installs over a
# directory in its store.
#
# Then the conf's contents identify the package's contents: a package built
# again from new sources has new paths in its conf, whatever its unit id.
#
# 3. What the rules do
#
# The conf is a source file, so buck2 keys it by its contents. The rule
# registers it in a db of its own, in buck-out, and the compiles that use
# the package are given that db. GHC still reads the package's interfaces,
# and loads its libraries, from where the conf says they are installed.
# The import dirs and libraries that the rule is given are inputs of those
# compiles too, through links into the project, and buck2 keys a link that
# leads out of the project by where it leads.
#
# A compile's dep file lists the package's interfaces that it used, through
# the links. So a package built again at a new path compiles again the
# modules that used its interfaces, and no others: the db itself is a
# phantom input (see Note [Package dbs as tagged inputs] in
# compile_per_module.bzl).
#
# 4. What breaks it
#
# A package which is modified or installed again at the same paths isn't
# noticed: the links lead where they did, so compiles, links, and splices
# that load the library keep their old results.
#
# The absolute paths also tie a build to where the packages are installed.
# So to get cache hits across machines you need those to line up. This will
# work naturally for e.g. Nix-built packages, but may or may not work for
# prebuilt packages from other sources.

haskell_binary = prelude_rule(
    name = "haskell_binary",
    impl = haskell_binary_impl,
    docs = """
        A `haskell_binary()` rule represents a groups of Haskell sources
        and deps which build an executable.
    """,
    examples = """
        ```
        haskell_binary(
          name = 'foo',
          srcs = [
            'Foo.hs',
          ],
        )
        ```
    """,
    further = None,
    attrs = (
        # @unsorted-dict-items
        {
            "exe_name": attrs.option(attrs.string(), default = None, doc = "The file name of the executable, if not the name of the target."),
            "main": attrs.option(
                attrs.string(),
                default = None,
                doc = """
                The main module serving as the entry point into the binary. If not specified,
                 the compiler default is used.
            """,
            ),
        }
        | native_common.link_group_deps()
        | native_common.link_group_public_deps_label()
        | native_common.link_style()
        | haskell_common.srcs_arg()
        | haskell_common.compiler_flags_arg()
        | haskell_common.deps_arg()
        | haskell_common.build_tool_depends_arg()
        | haskell_common.data_dirs_arg()
        | haskell_common.extra_srcs_arg()
        | haskell_common.run_tool_depends_arg()
        | {
            "deps_query": attrs.option(attrs.query(), default = None),
            "enable_profiling": attrs.bool(default = False),
            "link_deps_query_whole": attrs.bool(default = False),
            # See haskell_library's compile_granularity.
            "compile_granularity": attrs.option(attrs.enum(["target", "module"]), default = None),
            "_per_module_compile": attrs.default_only(attrs.exec_dep(providers = [RunInfo], default = "prelude//haskell/tools:per_module_compile")),
            "_per_module_deps": attrs.default_only(attrs.exec_dep(providers = [RunInfo], default = "prelude//haskell/tools:per_module_deps")),
            "splice_depends": attrs.list(attrs.dep(), default = []),  # see haskell_library's splice_depends
            "linker_flags": attrs.list(attrs.arg(), default = []),
            "platform": attrs.option(attrs.string(), default = None),
        }
        | buck.licenses_arg()
        | buck.labels_arg()
        | buck.contacts_arg()
        | {
            "auto_link_groups": attrs.bool(default = False),
            "link_group_map": LINK_GROUP_MAP_ATTR,
            "template_deps": attrs.list(attrs.exec_dep(providers = [HaskellLibraryProvider]), default = []),
            "_cxx_toolchain": toolchains_common.cxx(),
            "_haskell_toolchain": toolchains_common.haskell(),
        }
    ),
)

haskell_library = prelude_rule(
    name = "haskell_library",
    impl = haskell_library_impl,
    docs = """
        A `haskell_library()` rule is used to identity a group of
        Haskell sources.
    """,
    examples = """
        ```
        haskell_library(
          name = 'fileutil',
          srcs = [
            'FileUtil.hs',
          ],
        )
        ```
    """,
    further = None,
    attrs = (
        # @unsorted-dict-items
        haskell_common.srcs_arg()
        | haskell_common.compiler_flags_arg()
        | haskell_common.deps_arg()
        | haskell_common.exported_linker_flags_arg()
        | haskell_common.build_tool_depends_arg()
        | haskell_common.data_dirs_arg()
        | haskell_common.extra_srcs_arg()
        | native_common.link_whole(link_whole_type = attrs.bool(default = False))
        | native_common.preferred_linkage(preferred_linkage_type = attrs.enum(Linkage.values(), default = "any"))
        | {
            "enable_profiling": attrs.bool(default = False),
            "haddock_flags": attrs.list(attrs.arg(), default = []),
            # How finely the target is compiled: "target", by one `ghc
            # --make` action for the whole target, or "module", by an action
            # for each module (experimental). If it isn't set, the
            # toolchain's compile_granularity decides.
            "compile_granularity": attrs.option(attrs.enum(["target", "module"]), default = None),
            # Tools for per-module compilation
            "_per_module_compile": attrs.default_only(attrs.exec_dep(providers = [RunInfo], default = "prelude//haskell/tools:per_module_compile")),
            "_per_module_deps": attrs.default_only(attrs.exec_dep(providers = [RunInfo], default = "prelude//haskell/tools:per_module_deps")),
            # The dependencies, local or prebuilt, whose code the target's
            # Template Haskell splices and ANN pragmas run, including GHC's
            # own packages: template-haskell for splices that call its API or
            # use quotes, and base for splices that run code of their own
            # target. The target's compile (a Template Haskell module's,
            # with per_module) waits until the local ones, and the libraries
            # they depend on, are linked. Its splices can't run code of any
            # other library. (A dynamically linked GHC has its own packages
            # loaded already, so it doesn't enforce this for GHC's packages.)
            # The default, an empty list, means that splices run no
            # library's code.
            "splice_depends": attrs.list(attrs.dep(), default = []),
            # Libraries that are part of this one, as the C of a Cabal package
            # is part of its library: their objects are in its archive, and
            # linked into its shared library, and what depends on it isn't
            # linked with them again (nor with their own dependencies, which
            # the library should depend on). They should have static
            # preferred linkage, and their link info be objects
            # (use_archive = False, for a cxx_library).
            "internal_deps": attrs.list(attrs.dep(), default = []),
            # The internal_deps as built for profiling (as Cabal compiles a
            # package's C for each way): the profiled library has their
            # objects instead.
            "prof_internal_deps": attrs.list(attrs.dep(), default = []),
            # Whether the library's package is exposed: for a GHC that uses
            # its package database as an installed one (as its global one,
            # say). The build itself hides all packages.
            "exposed": attrs.bool(default = False),
            # Modules of the library that are only visible to modules
            # in the library itself (a Cabal package's other-modules).
            "hidden_modules": attrs.list(attrs.string(), default = []),
            # The soname of the library's shared library, when it isn't its
            # file's name.
            "soname": attrs.option(attrs.string(), default = None),
            "linker_flags": attrs.list(attrs.arg(), default = []),
            # The name the library's package has in the package db, for
            # `import "name" Module`. Not its id, which is derived from the
            # label and is unique.
            "package_name": attrs.option(attrs.string(), default = None),
            # Modules the library re-exports from the library of one of its
            # dependencies (or from itself, when there is none): the new name to
            # the dependency and the module's original name (the
            # `reexported-modules` of a Cabal package).
            "reexported_modules": attrs.dict(attrs.string(), attrs.tuple(attrs.option(attrs.dep()), attrs.string()), default = {}),
            # The library's unit id, when it must be a particular one (that of
            # a package GHC knows by its unit id, say: rts, ghc-internal).
            # Otherwise it is derived from the label.
            "unit_id": attrs.option(attrs.string(), default = None),
            # Its version, which GHC defines `VERSION_<package>` macros with:
            # they must agree with the ones of the package's cabal_macros.h.
            "package_version": attrs.option(attrs.string(), default = None),
            "platform": attrs.option(attrs.string(), default = None),
        }
        | buck.licenses_arg()
        | buck.labels_arg()
        | buck.contacts_arg()
        | {
            "template_deps": attrs.list(attrs.exec_dep(providers = [HaskellLibraryProvider]), default = []),
            "_cxx_toolchain": toolchains_common.cxx(),
            "_haskell_toolchain": toolchains_common.haskell(),
        }
    ),
)

haskell_prebuilt_library = prelude_rule(
    name = "haskell_prebuilt_library",
    impl = haskell_prebuilt_library_impl,
    docs = """
        A `prebuilt_haskell_library()` rule is used to identify Haskell
        prebuilt libraries and their associated interface files.
    """,
    examples = """
        ```
        prebuilt_haskell_library(
          name = 'file',
          static_interfaces = [
            'interfaces',
          ],
          shared_interfaces = [
            'interfaces_dyn',
          ],
          static_libs = [
            'libFileUtil.a',
          ],
          shared_libs = {
            'libFileUtil.so': 'libFileUtil.so',
          },
        )
        ```
    """,
    further = None,
    attrs = (
        # @unsorted-dict-items
        {
            "deps": attrs.list(
                attrs.dep(),
                default = [],
                doc = """
                Other `prebuilt_haskell_library()` rules from which this library
                 imports modules.
            """,
            ),
            "static_libs": attrs.list(
                attrs.source(),
                default = [],
                doc = """
                The libraries to use when building a statically linked top-level target.
            """,
            ),
            "shared_libs": attrs.dict(
                key = attrs.string(),
                value = attrs.source(),
                sorted = False,
                default = {},
                doc = """
                A map of shared library names to shared library paths to use when building a
                 dynamically linked top-level target.
            """,
            ),
            "runtime_shared_libs": attrs.dict(
                key = attrs.string(),
                value = attrs.source(),
                sorted = False,
                default = {},
                doc = """
                A map of shared library names to shared library paths that a dynamically
                 linked top-level target needs when it runs, but which should not be
                 explicitly linked. This is needed to support the RTS: GHC automatically
                 links the appropriate flavour of the RTS when linking an executable,
                 so we have to ensure the RTS shared libraries are available when
                 the executable runs.
            """,
            ),
            "exported_compiler_flags": attrs.list(
                attrs.string(),
                default = [],
                doc = """
                Compiler flags used by dependent rules when compiling with this library.
            """,
            ),
        }
        | haskell_common.exported_linker_flags_arg()
        | {
            "conf": attrs.source(doc = """
                The package's registration file, with absolute paths and without
                 the `pkgroot` field (as `ghc-pkg describe --expand-pkgroot` writes
                 it, less that field). The library gets a package db of its own
                 with just this package in it. The file's name has to end in
                 `.conf`. The package installed at the paths it names must never
                 change: this file is buck2's identity for the package.
            """),
            "cxx_header_dirs": attrs.list(attrs.source(), default = []),
            "enable_profiling": attrs.bool(default = False),
            "exported_post_linker_flags": attrs.list(attrs.arg(anon_target_compatible = True), default = []),
            "id": attrs.string(doc = """
                The package's unit id, as its `conf` gives it. 
            """),
            "import_dirs": attrs.list(attrs.source(allow_directory = True), default = [], doc = """
                The directories with the package's interface files.
            """),
            "pic_profiled_static_libs": attrs.list(attrs.source(), default = []),
            "pic_static_libs": attrs.list(attrs.source(), default = []),
            "profiled_static_libs": attrs.list(attrs.source(), default = []),
            "version": attrs.string(default = ""),
        }
        | buck.licenses_arg()
        | buck.labels_arg()
        | buck.contacts_arg()
        | {
            "_haskell_toolchain": toolchains_common.haskell(),
            "_library_less_conf": attrs.default_only(attrs.exec_dep(providers = [RunInfo], default = "prelude//haskell/tools:library_less_conf")),
        }
    ),
)

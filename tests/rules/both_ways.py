"""The checks of what holds however a target is compiled. Each builds its
fixtures both per-module and with --make (see COMPILES), and says how the
two differ where they should."""

import json
import os
import re
import sys

from harness import (
    COMPILES,
    append,
    compiled_modules,
    CheckFailed,
    DEV_LIBRARY_COMPILE,
    is_module_compile,
    Skipped,
    buck2,
    build,
    compiled,
    configured,
    db_names,
    expect,
    expect_output,
    expect_set,
    failed_compiles,
    file_names,
    index_files,
    known_failure,
    module_of,
    parse_conf,
    replace,
    restoring,
    tail,
    what_ran,
    what_ran_entries,
)


def check_make_build(st):
    """The fixtures build with --make too. Each fixture that sets
    COMPILE_GRANULARITY is compiled by one --make action, and the others as they
    always are: make-between's p and t and the explicit level imports
    fixtures per-module, make-lib and m with --make."""
    build(*[configured(t, "make") for t in st.targets])
    # Chain.P always compiles per-module and has no local dependencies.
    # Buck can reuse its compile from check_clean_build in this configuration.
    expect_set("compiles of the fixtures with --make", compiled(what_ran()) - {"p:Chain.P"},
               {"lib", "lib-user", "th-gen", "th-local-splice", "show", "th-prebuilt-splice", "th-make-dep", "mkrun",
                "ffi-import", "boot-cycle", "main", "reexport", "reexport-user", "flat-sources", "make-lib", "m", "t:Chain.T"}
               | ({"eli:E.Gen", "eli:E.Lib", "eli:E.Mk", "eli-reexport:ER.M", "eli-persist:P.Persist"} if st.eli else set()))


def check_local_splices(st):
    """A splice that runs code of another local library (C.Splice's runs
    TH.Gen's, MK.Run's runs make-lib's Q.Lib) or of its own target (P.Use's
    runs P.Gen's) compiles either way, and //th-internal-splice:use prints
    the value that P.Gen's splice made. With --make, it does so in prof mode
    too. check_local_splices_in_modes checks the other modes per-module."""
    build(*[configured(t, c) for t in ["//th-local-splice:th-local-splice", "//th-make-dep:mkrun", "//th-internal-splice:th-internal-splice"] for c in COMPILES])
    for c, mode in [("per-module", None), ("make", None), ("make", "prof")]:
        expect_output(configured("//th-internal-splice:use", c, mode), "compiled {}, in {} mode".format(c, mode or "dev"), "42")


def check_own_module_libraries(st):
    """//th-internal-splice:own-lib's splice runs P.LibGen, a module of the
    same target that uses //lib:lib, so splice_depends lists //lib:lib. It
    prints A.Mid's mid in both dev and prof modes."""
    for c in COMPILES:
        for mode in [None, "prof"]:
            expect_output(configured("//th-internal-splice:own-lib", c, mode), "compiled {}, in {} mode".format(c, mode or "dev"), "2")


def check_own_boot_splices(st):
    """Splices that run code from a module of their own target that is behind
    an hs-boot file. OB.A imports OB.B with {-# SOURCE #-}, and the splices
    run OB.A's code, which runs OB.B's. Per-module, OB.T, which only reaches
    OB.B through the boot file, fails to compile: outside the worker, the
    dep file check fails it (see DepFile in tools/ghc-api), and in the
    worker GHC's linker refuses OB.B, or with GHC 9.14 panics. With --make,
    OB.T compiles. OB.U also imports OB.B normally, through OB.C, so it
    compiles either way, except that in the worker it may fail too, since
    its session only has OB.B's boot interface."""
    p = build(configured("//th-own-boot:boot-only", "per-module"), keep_going=True)
    expect_set("the modules whose compiles failed", failed_compiles(p.stderr), {"boot-only:OB.T"})
    build(configured("//th-own-boot:boot-only", "make"))
    build(configured("//th-own-boot:both", "make"))
    p = build(configured("//th-own-boot:both", "per-module"), keep_going=True)
    if not st.worker:
        expect("//th-own-boot:both builds per-module (got:\n{})".format(tail(p.stderr, 15)), p.returncode == 0)


def check_rts_flags(st):
    """The module needs the implicit Prelude. The flags on either side of
    the RTS options must stay in order. Haddock takes the RTS options
    directly on its command line."""
    build(*[configured("//rtsflags:rtsflags", c) for c in COMPILES])
    cmd = buck2("aquery", "attrfilter(category, haskell_haddock, all_actions(//rtsflags:rtsflags))", "--output-attribute", "cmd").stdout
    expect("Haddock gets the RTS options directly", "+RTS, -A16m, -RTS" in cmd)


def check_index(st):
    """The index contains each module's .hie file. The package's import
    directory must stay independent of those files."""
    for c in COMPILES:
        target = configured("//index:index[interfaces]", c)
        interfaces = build(target, "--show-full-simple-output").stdout.strip().splitlines()[-1]
        expect_set("index files in {}".format(target), {f for f in file_names(interfaces) if f.endswith(".hie")}, set())
        expect_set("the .hie files of //index:index's index, compiled {}".format(c), index_files("//index:index", compile=c), {"A.hie", "B.hie"})


def check_module_moved(st):
    """A module moved from a target to its dependency (MV.X, from
    //module-move:hi to //module-move:lo): its importer compiles against the
    dependency's, not the interface its old target left behind."""
    for c in COMPILES:
        expect_output(configured("//module-move:main", c), "before MV.X moves, compiled {}".format(c), "12")
    replace("module-move/BUCK.fixture", '''srcs = {"MV.Lo": "MV/Lo.hs"}''', '''srcs = {"MV.Lo": "MV/Lo.hs", "MV.X": "MV/X.hs"}''')
    replace("module-move/BUCK.fixture", '''"MV.X": "MV/X.hs", "MV.Y": "MV/Y.hs"''', '''"MV.Y": "MV/Y.hs"''')
    replace("module-move/MV/X.hs", "x = 2", "x = 3")
    for c in COMPILES:
        expect_output(configured("//module-move:main", c), "after MV.X moves, compiled {}".format(c), "13")


def check_discovered_module(st):
    """A new module that a preprocessor finds by listing a directory, as
    hspec-discover finds specs, compiles the preprocessed module again.
    //build-tools:discover's BT.Disc is written by bt-discover, which imports
    each module in BT/Disc. Adding BT/Disc/B.hs to the target's sources
    changes no file that BT.Disc's compile names, but it changes what the
    preprocessor writes. Compiled per-module, the target's other modules
    don't compile again, including BT.DiscUser, which finds BT.Disc.A's
    interface through its interface map."""
    targets = {c: configured("//build-tools:discover", c) for c in COMPILES}
    build(*targets.values())
    with open("build-tools/BT/Disc/B.hs", "w") as f:
        f.write("module BT.Disc.B where\n")
    replace("build-tools/BUCK.fixture", '"BT.Disc.A": "BT/Disc/A.hs"}', '"BT.Disc.A": "BT/Disc/A.hs", "BT.Disc.B": "BT/Disc/B.hs"}')
    for c, t in targets.items():
        build(t)
        ran = compiled(what_ran())
        if c == "make":
            expect_set("compiles after adding BT/Disc/B.hs, compiled with --make", ran, {"discover"})
        else:
            expect_set("compiles after adding BT/Disc/B.hs, compiled {}".format(c), ran, {"discover:BT.Disc", "discover:BT.Disc.B"})


def check_header_change(st):
    """An edit to a header in a target's srcs, which a module #includes,
    compiles the module again."""
    targets = {c: configured("//header:header", c) for c in COMPILES}
    build(*targets.values())
    replace("header/Hdr/value.h", "VALUE 1", "VALUE 2")
    expected = {"per-module": {"header:Hdr.M"}, "make": {"header"}}
    for c, t in targets.items():
        build(t)
        expect_set("compiles after an edit to Hdr/value.h, compiled {}".format(c), compiled(what_ran()), expected[c])


def check_cpp_include_change(st):
    """An edit to a header of a target's cpp_includes compiles again the
    modules that use CPP, and not the others: //cpp-includes's CI.Uses, but
    not CI.Plain."""
    targets = {c: configured("//cpp-includes:cpp-includes", c) for c in COMPILES}
    build(*targets.values())
    replace("cpp-includes/macros.h", "CI_VALUE 1", "CI_VALUE 2")
    expected = {"per-module": {"cpp-includes:CI.Uses"}, "make": {"cpp-includes"}}
    for c, t in targets.items():
        build(t)
        expect_set("compiles after an edit to macros.h, compiled {}".format(c), compiled(what_ran()), expected[c])


def check_th_files(st):
    """An edit to a file of extra_srcs that a splice declared with
    addDependentFile compiles again the module whose splice read it, which
    then sees the new text: per-module, only //th-files:th-files's F.Embed,
    not F.Other, which runs a splice too, nor F.Plain. An edit to a file
    that no splice declared compiles again only the modules that may run a
    build tool, which might read it: //th-files:tool's F.Pre, which runs a
    preprocessor. A --make compile has all of extra_srcs as plain inputs,
    so it compiles again after either edit."""
    for c in COMPILES:
        expect_output(configured("//th-files:show", c), "before msg.txt changes, compiled {}".format(c), "one")
    replace("th-files/msg.txt", "one", "two")
    expected = {"per-module": {"th-files:F.Embed"}, "make": {"th-files"}}
    for c in COMPILES:
        build(configured("//th-files:th-files", c))
        expect_set("compiles after an edit to msg.txt, compiled {}".format(c), compiled(what_ran()), expected[c])
        expect_output(configured("//th-files:show", c), "after msg.txt changes, compiled {}".format(c), "two")
    for c in COMPILES:
        build(configured("//th-files:tool", c))
    replace("th-files/unread.txt", "unread", "still unread")
    expected = {"per-module": {"tool:F.Pre"}, "make": {"th-files", "tool"}}
    for c in COMPILES:
        build(configured("//th-files:th-files", c), configured("//th-files:tool", c))
        expect_set("compiles after an edit to unread.txt, compiled {}".format(c), compiled(what_ran()), expected[c])


def check_preprocessor_inputs(st):
    """F.Pre's preprocessor reads its template from a data directory and
    its imports from extra_srcs. Changing only the imports must update the
    module graph before F.Pre compiles again."""
    targets = {c: configured("//th-files:tool", c) for c in COMPILES}
    build(*targets.values())
    replace("th-files/imports.txt", "-- imports", "import F.Plain ()")
    for c, t in targets.items():
        build(t)
        if c == "per-module":
            expect("dependency analysis ran after the imports changed", any(category == "haskell_deps" for _, category, _, _ in what_ran()))


def make_compile_dbs(target):
    """The package dbs of `target`'s --make compile in dev mode, by short
    name. aquery doesn't take a target's modifiers, so --make's is passed
    with -m, and it prints the command as one string."""
    out = buck2("aquery", "-m", "//compile:make", "all_actions({})".format(target), "--output-attribute", "category", "--output-attribute", "identifier", "--output-attribute", "cmd", "--json").stdout
    for action in json.loads(out).values():
        if action.get("category") == "haskell_compile" and action.get("identifier") == DEV_LIBRARY_COMPILE:
            cmd = action["cmd"].strip("[]").split(", ")
            return db_names(cmd[n + 1] for n, a in enumerate(cmd) if a == "-package-db")
    raise CheckFailed("no --make compile of {}".format(target))


def check_make_th_dbs(st):
    """With --make, a target's compile gets the final package db of a local
    dependency only if its splice_depends lists it, as a
    per-module Template Haskell module does. For the other local
    dependencies, it gets a db that names no library, so it doesn't wait
    for their libraries to be linked. th-local-splice lists //th-gen:th-gen
    but not //lib:lib, and th-prebuilt-splice lists neither."""
    expect_set("th-local-splice's package dbs with --make", make_compile_dbs("root//th-local-splice:th-local-splice"), {"lib:nolib", "th-gen:final", "prebuilt"})
    expect_set("th-prebuilt-splice's package dbs with --make", make_compile_dbs("root//th-prebuilt-splice:th-prebuilt-splice"), {"lib:nolib", "th-gen:nolib", "prebuilt"})


def check_th_modes(st):
    """Splices run in the other build modes: opt (static, -dynamic-too) and
    prof, whose profiled compiles load unprofiled libraries into GHC's
    interpreter. //th-make-dep:lit prints MK.Lit's splice, which runs
    template-haskell's code, as in dev mode."""
    compile_of_lit = {"per-module": "th-make-dep:MK.Lit", "make": "th-make-dep"}
    for c in COMPILES:
        for mode in ["opt", "prof"]:
            target = configured("//th-make-dep:lit", c, mode)
            build(target)
            ran = compiled(what_ran())
            expect("{} compiled in {} mode (ran: {})".format(compile_of_lit[c], mode, sorted(ran)), compile_of_lit[c] in ran)
            expect_output(target, "compiled {}, in {} mode".format(c, mode), "2")


def check_toolchain_th(st):
    """With Template Haskell enabled by the toolchain's flags, a module
    without a LANGUAGE pragma, which runs a splice, compiles: the build is
    the check. (At the end: it changes the configuration.)"""
    buck2("build", "-c", "haskell.compiler_flags=-XTemplateHaskell", *[configured("//toolchain-th:toolchain-th", c) for c in COMPILES])


def check_toolchain_index(st):
    """With -fwrite-ide-info in the toolchain's flags, a library has an
    index with each module's .hie file. (At the end: it changes the
    configuration.)"""
    for c in COMPILES:
        expect_set("the .hie files of //lib:lib's index, compiled {}, with the toolchain's -fwrite-ide-info".format(c),
                   index_files("//lib:lib", "-c", "haskell.compiler_flags=-fwrite-ide-info", compile=c),
                   {"Base.hie", "Mid.hie", "Unused.hie"})


@known_failure("with --make, a splice isn't run again when only the code it runs changes")
def check_th_body_change(st):
    """A change to the body of TH.Gen's gen, which leaves its type and so its
    ABI the same, runs C.Splice's splice of gen again: //th-local-splice:show
    prints the new value. This check runs with --make alone, and
    check_th_body_change_recompiles checks the same per-module."""
    for c in ["make"]:
        expect_output(configured("//th-local-splice:show", c), "before the edit to TH.Gen, compiled {}".format(c), "43")
    replace("th-gen/TH/Gen.hs", "integerL 42", "integerL 43")
    for c in ["make"]:
        expect_output(configured("//th-local-splice:show", c), "after the edit to TH.Gen, compiled {}".format(c), "44")


def check_native_soname_for_splices(st):
    """Splices find a native library whose soname isn't of the form
    libfoo.so: V.S's runs code that calls libver.so.1. (Not on macOS, whose
    libraries have no sonames.)"""
    if sys.platform == "darwin":
        raise Skipped("macOS's libraries have no sonames")
    for c in COMPILES:
        expect_output(configured("//th-native-soname:show", c), "compiled {}".format(c), "5")


def check_static_only_splices(st):
    """Splices run the code of two libraries that are only linked
    statically, gen2 and gen, which gen2 calls, from binaries linked with
    either static style. The libraries' packages of both styles name their
    shared libraries, so that GHC loads those rather than archives."""
    for c in COMPILES:
        for binary in ["static", "static-pic"]:
            expect_output(configured("//th-static-only:" + binary, c), "compiled {}".format(c), "7")
    for lib in ["gen", "gen2"]:
        out = buck2("aquery", "all_actions(root//th-static-only:{})".format(lib), "--output-all-attributes").stdout
        confs = {v.get("identifier"): v.get("contents", "") for v in json.loads(out).values() if v.get("kind") == "write"}
        for style in ["static", "static_pic"]:
            conf = parse_conf(confs.get("pkg-{}.conf".format(style), ""))
            # The library's path is made from its contents, so only the end
            # of its directory is known.
            dirs = conf.get("dynamic-library-dirs", [])
            expect("{}'s {} package names its shared library (dynamic-library-dirs: {})".format(lib, style, dirs),
                   len(dirs) == 1 and dirs[0].startswith('"${pkgroot}/') and dirs[0].endswith('/lib-shared"'))


@known_failure("with --make, a splice can't call its own target's C libraries")
def check_own_native_libraries_for_splices(st):
    """Splices find the native libraries of their own targets: A.S's and
    B.S's splices run their targets' own modules, which call their targets'
    own C libraries. This check runs with --make alone, and
    check_own_native_libraries_per_module checks it per-module."""
    for c in ["make"]:
        expect_output(configured("//th-own-native:show", c), "compiled {}".format(c), "(9,11)")


def check_external_interpreter_native_splices(st):
    """With -fexternal-interpreter in the toolchain's compiler flags, splices
    that call native libraries run in the opt and prof modes too: U.V's and
    U.W's splices, which run //c-lib:c-lib's code through
    //ffi-import:ffi-import, compile with --make.

    In those modes the external interpreter is static or profiled, and it
    loads ffi-import's archive with GHC's own linker. Only the libraries that
    ffi-import's package db names are loaded, so this relies on the db
    naming c-lib."""
    for mode in ["opt", "prof"]:
        buck2("build", "-c", "haskell.compiler_flags=-fexternal-interpreter", configured("//th-ffi-splice:th-ffi-splice", "make", mode))


def check_external_interpreter_prof_library(st):
    """With -fexternal-interpreter in the toolchain's compiler flags, a
    profiled splice runs a local library's code: C.Splice's splice, which
    runs TH.Gen of //th-gen:th-gen, compiles with --make in prof mode. The
    profiled interpreter loads th-gen's profiled archive. Its non-profiled
    shared library would crash the interpreter."""
    buck2("build", "-c", "haskell.compiler_flags=-fexternal-interpreter", configured("//th-local-splice:th-local-splice", "make", "prof"))


@known_failure("with --make, a splice isn't run again when only the code it runs changes")
def check_native_library_change(st):
    """U.V's and U.W's splices run //c-lib:c-lib's code, through
    //ffi-import:ffi-import and //ffi-import:ffi-wrap, and c-lib calls
    //c-lib:c-base. After a change to c-lib, the splices run the new code.
    This check runs with --make alone, and
    check_native_library_change_recompiles checks the same per-module."""
    def check():
        for c in ["make"]:
            expect_output(configured("//th-ffi-splice:show", c), "before the edit to //c-lib:c-lib, compiled {}".format(c), "(7,7)")
        replace("c-lib/cl.c", "return 7", "return 8")
        for c in ["make"]:
            expect_output(configured("//th-ffi-splice:show", c), "after the edit to //c-lib:c-lib, compiled {}".format(c), "(8,8)")
    restoring("c-lib/cl.c", check)


def check_haddock(st):
    """The documentation of //haddock:doc and //haddock:doc-kept has their
    modules' doc comments, compiled either way. doc-kept is compiled with
    -haddock, so from GHC 9.12 haddock reads the docs from the interfaces of
    its compile (--no-compilation) rather than compiling it again. doc isn't,
    so haddock compiles it."""
    for docs in ["docs", "docs-kept"]:
        for c in COMPILES:
            out = buck2("build", "--show-full-output", configured("//haddock:" + docs, c)).stdout.split()[-1]
            with open(os.path.join(out, "D-A.html")) as f:
                html = f.read()
            expect("//haddock:{}, compiled {}, has a's doc comment".format(docs, c), "The documentation of a." in html)
    for lib, from_interfaces in [("doc", False), ("doc-kept", st.haddock_reads_interfaces)]:
        cmd = buck2("aquery", "attrfilter(category, haskell_haddock, all_actions(//haddock:{}))".format(lib), "--output-attribute", "cmd").stdout
        expect("haddock {} //haddock:{}'s interfaces".format("reads" if from_interfaces else "doesn't read", lib),
               ("--no-compilation" in cmd) == from_interfaces)


def check_data_dirs(st):
    """A splice reads a data file with a Paths_<pkg> module, which finds
    the file through the variable that data_dirs sets. In
    //data-dirs:data-dirs, the module is Paths_dd, from a library. In
    //data-dirs:own-data, it is Paths_own, a module of the target itself.
    With per_module, the module that has the splice compiles outside the
    worker, even when the project has a worker, because the worker can't set
    the variable for one compile (see Note [Data files of splices]).

    The splice of //data-dirs:no-data runs a library that has data_dirs but
    no Paths_dd module. So the module that has the splice gets no
    variables, and it compiles in the worker when there is one."""
    for name, where in [("data-dirs", "Local"), ("own-data", "Local"), ("no-data", "Worker" if st.worker else "Local")]:
        for c in COMPILES:
            target = configured("//data-dirs:" + name, c)
            build(target)
            if c == "per-module":
                ran = {module_of(e): e["reproducer"].get("executor", "") for e in what_ran_entries() if is_module_compile(e)}
                # The first compile that buck2 sends to a worker has the executor
                # WorkerInit rather than Worker, because it also starts the worker.
                executor = {"WorkerInit": "Worker"}.get(ran.get(name + ":Main"), ran.get(name + ":Main"))
                expect_set("how //data-dirs:{}'s Main compiled".format(name), {executor}, {where})
            expect_output(target, "{}, compiled {}".format(name, c), "hello")


def check_configurations(st):
    """l is built in two configurations in one build, with the same unit id
    and soname in both. Its v is 4 in the execution platform's configuration,
    and 3 in the target platform's. tool's splice (tool is gen's build tool)
    runs the execution platform's l, and user's runs the target platform's.
    Each gets its own configuration's l.

    Per-module, buck2 starts a worker of the toolchain's for each
    configuration."""
    for c in COMPILES:
        gen, show = configured("//th-exec-config:gen", c), configured("//th-exec-config:show", c)
        out = buck2("build", "--show-full-output", gen, show).stdout
        entries = what_ran_entries()
        path = [line.split()[1] for line in out.splitlines() if line.split() and line.split()[0].startswith("root//th-exec-config:gen")][0]
        with open(path) as f:
            value = f.read().strip()
        expect("compiled {}, tool's splice ran the execution platform's l (gen.txt: {!r})".format(c, value), value == "4")
        expect_output(show, "(the target platform's l), compiled {}".format(c), "3")
        if c == "per-module" and st.worker:
            inits = {}
            for e in entries:
                m = re.match(r"^(\S+) \(cfg:([^)]*)\) \(", e["identity"])
                if m and is_module_compile(e) and e["reproducer"].get("executor") == "WorkerInit":
                    inits[m.group(2)] = inits.get(m.group(2), 0) + 1
            expect("a worker for each configuration (started: {})".format(inits), sorted(inits.values()) == [1, 1])


def check_diagnostics(st):
    """A target compiled per-module has a [diagnostics.txt] with its modules'
    warnings, with their file and line: D.Warn's unused binding. A warning
    stays there when its module isn't compiled again: an edit to D.Other
    leaves D.Warn's. A target compiled with --make has no
    [diagnostics.txt]."""
    def diagnostics(name):
        out = buck2("build", "--show-full-output", "//diagnostics:{}[diagnostics.txt]".format(name)).stdout
        path = [line.split()[1] for line in out.splitlines() if line.startswith("root//diagnostics:")][0]
        with open(path) as f:
            return f.read()
    text = diagnostics("per-module")
    expect("//diagnostics:per-module[diagnostics.txt] has D.Warn's warning, with its line (got {!r})".format(text),
           "unusedThing" in text and "Warn.hs:4:" in text)
    p = buck2("build", "//diagnostics:make[diagnostics.txt]", ok=False)
    expect("//diagnostics:make has no [diagnostics.txt]", p.returncode != 0)
    append("diagnostics/D/Other.hs", "\n-- an edit\n")
    text = diagnostics("per-module")
    ran = compiled_modules(what_ran())
    expect("after an edit to D.Other, D.Warn isn't compiled again (compiled: {})".format(sorted(ran)), "per-module:D.Warn" not in ran)
    expect("after an edit to D.Other, [diagnostics.txt] still has D.Warn's warning (got {!r})".format(text), "unusedThing" in text)


def check_th_boot_cycles(st):
    """Tie.I and Tie.K run Template Haskell, and each one's boot file is
    below the other: the target builds."""
    for c in COMPILES:
        build(configured("//th-boot-cycles:th-boot-cycles", c))

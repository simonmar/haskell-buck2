"""The checks of the rest of the rules: haskell_test, linking, the
toolchains, and the use of a remote cache."""

import json
import os
import re
import socket
import stat
import subprocess
import sys
import tempfile
import time
import urllib.request

from harness import Skipped, IDENTITY, LOG_DIR, COMPILES, append, buck2, build, compiled_modules, configured, expect, expect_output, expect_set, compiles_module, module_name, replace, restoring, tail, target_name, what_ran, write


def check_library_less_conf(st):
    """library_less_conf.py leaves out of a conf the fields that name the
    package's libraries, whatever their case and however many lines their
    values take, and keeps the others."""
    conf = (
        "name: p\n"
        "import-dirs:\n"
        "    /p/imports\n"
        "library-dirs: /p/lib\n"
        "    /p/lib2\n"
        "Hs-Libraries: HSp\n"
        "extra-libraries:\n"
        "    z\n"
        "depends: base\n"
    )
    write("library-less-in.conf", conf)
    buck2("run", "prelude//haskell/tools:library_less_conf", "--", os.path.abspath("library-less-in.conf"), os.path.abspath("library-less-out.conf"))
    with open("library-less-out.conf") as f:
        out = f.read()
    expect("the library fields are gone (got:\n{})".format(out), out == "name: p\nimport-dirs:\n    /p/imports\ndepends: base\n")


def check_test_build_tools(st):
    """Tests and executables run with their run_tool_depends on PATH.
    uses-tool and uses-run-tool are tests that run //test-suite:tool by
    name, and runs-tool is an executable that does the same with
    `buck2 run`.

    A run tool is built in the configuration of the target that runs it,
    and a build tool is built for the execution platform. uses-tool lists
    the tool as both, as a Cabal test-suite does with its
    build-tool-depends, so the tool is built in two configurations.
    build-tool-only lists it as a build tool only, so it is only built for
    the execution platform."""
    buck2("test", "//test-suite:uses-tool", "//test-suite:uses-run-tool", "//test-suite:build-tool-only")
    expect_output("//test-suite:runs-tool", "with buck2 run", "ok")
    for target, configurations, with_own in [("uses-tool", 2, True), ("uses-run-tool", 1, True), ("runs-tool", 1, True), ("build-tool-only", 1, False)]:
        deps = buck2("cquery", "deps(//test-suite:{})".format(target)).stdout
        own = re.search(r"^root//test-suite:{} \((\S+)\)$".format(target), deps, re.M).group(1)
        tool = set(re.findall(r"^root//test-suite:tool \((\S+)\)$", deps, re.M))
        expect("//test-suite:tool is built in {} configuration(s), {}including //test-suite:{}'s (got: {}; its own: {})".format(
                   configurations, "" if with_own else "not ", target, sorted(tool), own),
               len(tool) == configurations and (own in tool) == with_own)


def check_haddock_build_tools(st):
    """Haddock runs a library's build tools, as the library's compile does:
    //build-tools:flags-docs documents //build-tools:flags, every module of
    which runs bt-copy. It also runs the library's splices:
    //th-internal-splice:docs documents a library one of whose splices runs
    another of its modules."""
    build("//build-tools:flags-docs", "//th-internal-splice:docs")


def check_data_files(st):
    """A binary with data_dirs finds its data files through the variables
    they set, both with `buck2 run` and as a test."""
    expect_output("//test-suite:reads-data-bin", "with buck2 run", "hello")
    buck2("test", "//test-suite:reads-data")


def check_test_labels(st):
    """A test's labels are the test's, so `buck2 test --exclude manual`
    leaves out //test-suite:manual, which fails."""
    p = buck2("test", "//test-suite:manual", ok=False)
    expect("//test-suite:manual fails when it is asked for", p.returncode != 0)
    p = buck2("test", "//test-suite:", "--exclude", "manual", ok=False)
    expect("`buck2 test //test-suite: --exclude manual` passes (got:\n{})".format(tail(p.stderr, 15)), p.returncode == 0)


def check_profiled_shared_only(st):
    """A profiled binary links the profiled archive of a library that is
    otherwise only shared. Without profiled shared libraries, that is so
    even for a binary whose link_style is shared."""
    for c in COMPILES:
        for binary in ["static", "static-pic", "shared"]:
            expect_output(configured("//prof-shared:" + binary, c), "compiled {}".format(c), "7")


def check_profiled_shared(st):
    """With the toolchain's profiled_shared, a profiled binary whose
    link_style is shared links the profiled shared library of a library,
    and the binary runs. The library is only linked shared, so on Linux its
    profiled shared variant has a compile of its own, with no profiled static
    compile. On macOS, executables link static_pic, which a library that is
    only linked shared still has, so there the profiled shared variant comes
    from the profiled static_pic compile, with -dynamic-too, as the
    unprofiled shared variant does."""
    if not st.profiled_shared:
        raise Skipped("profiled shared libraries need GHC 9.12 or later")
    option = ["-c", "haskell.profiled_shared=true"]

    def check():
        for c in COMPILES:
            # The edit makes the library compile again, in case an earlier
            # check has built it in the same configuration.
            append("prof-shared/PS/Lib.hs", "\n-- an edit\n")
            target = configured("//prof-shared:shared", c)
            out = buck2("run", *option, target).stdout.strip()
            expect("{} should print 7 compiled {}; it printed {}".format(target, c, out), out == "7")
            # A compile's identifier starts with its variant, such as
            # "shared-prof". It may have "+shared" after the variant when the
            # compile uses -dynamic-too, and "/<module>" for a compile per module.
            variants = {identifier.split("/")[0] for t, category, identifier, _ in what_ran() if t == "prof-shared:lib" and category == "haskell_compile"}
            profiled = {v.replace("+shared", "").replace("-prof", "") for v in variants if "-prof" in v}
            expected = "static_pic" if sys.platform == "darwin" else "shared"
            expect("//prof-shared:lib compiled {} has one profiled compile, of its {} variant (it compiled {})".format(c, expected, ", ".join(sorted(variants))),
                   profiled == {expected})
            binary = list(json.loads(buck2("build", *option, target, "--show-full-json-output").stdout).values())[0]
            libraries = _needed_libraries(binary)
            expect("{} compiled {} links the library's profiled shared library (it needs {})".format(target, c, ", ".join(libraries)),
                   any("prof-shared" in l and re.search(r"_p\.(so|dylib)$", l) for l in libraries))

    restoring("prof-shared/PS/Lib.hs", check)


def check_static_dep_of_shared(st):
    """A library that can be linked shared depends on a library that is only
    linked statically. A binary linked shared runs, and it needs the first
    library's shared library but not one of the second's, whose code is in
    the first's. With the toolchain's profiled_shared, the same holds for a
    profiled binary linked shared, and its profiled shared libraries. The
    profiled shared variant of the first library compiles against a profiled
    shared package of the second, which nothing links."""
    binaries = [("//static-dep:shared", [], ".")]
    if st.profiled_shared:
        binaries.append(("//static-dep:prof-shared", ["-c", "haskell.profiled_shared=true"], "_p."))
    for c in COMPILES:
        for name, option, suffix in binaries:
            target = configured(name, c)
            out = buck2("run", *option, target).stdout.strip()
            expect("{} should print 7 compiled {}; it printed {}".format(target, c, out), out == "7")
            binary = list(json.loads(buck2("build", *option, target, "--show-full-json-output").stdout).values())[0]
            libraries = [l for l in _needed_libraries(binary) if "static-dep" in l]
            expect("{} compiled {} needs b's library, with {} before its extension, and none of a's (it needs {})".format(target, c, suffix, ", ".join(libraries)),
                   len(libraries) == 1 and "static-dep_b" + suffix in libraries[0])
            if suffix == "_p.":
                # A profiled shared library has to be linked against the
                # profiled shared libraries of GHC's packages. On macOS, a
                # library linked against the unprofiled ones calls their
                # code, which crashes or gives wrong results.
                # The library is in the binary's tree of shared libraries,
                # next to the binary.
                lib_name = os.path.basename(libraries[0])
                lib = next(os.path.join(d, lib_name) for d, _, files in os.walk(os.path.dirname(binary)) if lib_name in files)
                unprofiled = [l for l in _needed_libraries(lib) if l.startswith("libHS") and "_p-" not in l]
                expect("{} compiled {}: b's profiled shared library needs only profiled GHC libraries (it needs {})".format(target, c, ", ".join(unprofiled)),
                       not unprofiled)


def check_fully_static(st):
    """A splice runs during the build and the executable calls a C function.
    Opt mode links the Haskell libraries statically. The system linker needs
    -static as well to link libc and GMP statically."""
    gmp = os.environ.get("STATIC_GMP")
    if not gmp:
        raise Skipped("needs the musl toolchain and static GMP")
    flags = "haskell.linker_flags=-optl-static -L" + gmp + "/lib"
    for c in COMPILES:
        target = configured("//th-internal-splice:with-c", c, mode="opt")
        binary = build(target, "-c", flags, "--show-full-simple-output").stdout.strip()
        libraries = _needed_libraries(binary)
        expect("{} needs shared libraries: {}".format(target, libraries), not libraries)
        headers = subprocess.run(["readelf", "-l", binary], capture_output=True, text=True, check=True).stdout
        expect("{} has a dynamic loader".format(target), "INTERP" not in headers)
        out = subprocess.run([binary], capture_output=True, text=True, check=True).stdout.strip()
        expect("{} should print (42,5), got {}".format(target, out), out == "(42,5)")


def _needed_libraries(binary):
    """The names of the shared libraries that the binary needs."""
    if sys.platform == "darwin":
        out = subprocess.run(["otool", "-L", binary], capture_output=True, text=True, check=True).stdout
        return [os.path.basename(line.split()[0]) for line in out.splitlines()[1:] if line.strip()]
    out = subprocess.run(["readelf", "-d", binary], capture_output=True, text=True, check=True).stdout
    return re.findall(r"\(NEEDED\)\s+Shared library: \[([^\]]+)\]", out)


def _link_package_flags(target):
    """The package flags in the arguments file of the target's link (which
    the build has made): -no-auto-link-packages, and each -package-db and
    -package-id with its argument."""
    # The link's command names its arguments file as @FILE. aquery gives the
    # command of the target in the configuration that `build` builds.
    out = buck2("aquery", "attrfilter(category, haskell_link, {})".format(target), "--output-attribute", "cmd").stdout
    files = re.findall(r"@(buck-out/[^,\]]*args\.haskell_link_argsfile)", out)
    expect("{}'s link has one arguments file (found {})".format(target, files), len(files) == 1)
    with open(files[0]) as f:
        args = f.read().split()
    flags = []
    for i, arg in enumerate(args):
        if arg == "-no-auto-link-packages":
            flags.append(arg)
        elif arg in ("-package-db", "-package-id"):
            flags.append(arg + " " + args[i + 1])
    return flags


def check_own_rts(st):
    """A binary that depends on an RTS that the project provides (a package
    with is_rts, which //own-rts:rts makes of the compiler's RTS) links that
    RTS by its package. The link passes -no-auto-link-packages, and the
    RTS's package database and unit id, and no other package flags. GHC
    chooses the RTS's library from the way that it links, so
    //own-rts:threaded, linked -threaded, gets the threaded RTS. A binary
    without such a dependency (//main:main) has no package flags."""
    expect_output("//own-rts:main", "linked with the project's RTS", "False")
    expect_output("//own-rts:threaded", "linked -threaded with the project's RTS", "True")
    build("//main:main")
    for target in ["//own-rts:main", "//own-rts:threaded"]:
        flags = _link_package_flags(target)
        expect("{}'s link passes -no-auto-link-packages, one -package-db, and -package-id for the RTS (got {})".format(target, flags),
               len(flags) == 3 and flags[0] == "-no-auto-link-packages" and flags[1].startswith("-package-db ")
               and re.fullmatch(r"-package-id rts-[\d.]+", flags[2]) is not None)
    expect_set("package flags of //main:main's link", set(_link_package_flags("//main:main")), set())


def check_bootstrap_toolchain(st):
    """Ordinary targets use the full toolchain. Its tools and the prebuilt
    packages they can depend on use just the bootstrap toolchain."""
    def toolchains(target):
        query = "filter('^toolchains//:haskell', deps({}, 1))".format(target)
        return set(buck2("uquery", query).stdout.splitlines()) - {target}

    for target in ("//main:main", "//lib:lib"):
        expect_set("toolchain of " + target, toolchains(target), {"toolchains//:haskell"})
    for target in ("toolchains//:haskell-per-module-deps", "third-party-haskell//:base"):
        expect_set("toolchain of " + target, toolchains(target), {"toolchains//:haskell-bootstrap"})
    build("toolchains//:haskell-per-module-deps", "-c", "haskell.compile_granularity=module")


def check_per_module_tool_overrides(st):
    """A project can build all three tools with its own Haskell toolchain.
    Buck uses the supplied binaries and omits the defaults."""
    path = "buck2/toolchains/BUCK"

    def check():
        write(path, """load(":defaults.bzl", "default_haskell_toolchain", "default_toolchains")
load(":haskell.bzl", "haskell_bootstrap_toolchain")
load("@prelude//toolchains:haskell.bzl", "haskell_toolchain_with_tools")
load("@third-party-haskell//:tools.bzl", "GHC", "GHC_DYNAMIC", "GHC_VERSION")

default_toolchains()
haskell_bootstrap_toolchain(
    name = "custom-bootstrap",
    compiler = GHC,
    dynamic_ghc = GHC_DYNAMIC,
    ghc_version = GHC_VERSION,
)
haskell_toolchain_with_tools(
    name = "custom",
    bootstrap = ":custom-bootstrap",
    dynamic_ghc = GHC_DYNAMIC,
    per_module_worker = "builtin",
)
default_haskell_toolchain(
    name = "haskell",
    per_module_deps = ":custom-per-module-deps",
    per_module_compile = ":custom-per-module-compile",
    per_module_worker = "builtin",
    per_module_worker_program = ":custom-worker",
)
""")
        tools = {"toolchains//:custom-" + name for name in ("per-module-deps", "per-module-compile", "worker")}
        declared = buck2("uquery", "kind('haskell_binary', toolchains//: + prelude//haskell/tools:)").stdout
        expect_set("declared GHC API tools", set(declared.splitlines()), tools)
        deps = buck2("cquery", "kind('haskell_binary', deps(toolchains//:haskell))").stdout
        expect_set("GHC API tools used by toolchains//:haskell", {line.split()[0] for line in deps.splitlines()}, tools)

    restoring(path, check)


# The names of the tools that the toolchains once ran from the daemon's PATH.
_TOOLS = ["ghc", "ghc-pkg", "haddock", "hsc2hs"]
_C_TOOLS = ["clang", "clang++", "c++", "g++"]


def check_toolchain_paths(st):
    """The toolchains run the tools that the project names (in tools.bzl,
    which `cabal buck2` writes), not those on the PATH of the buck2 daemon:
    with tools of the same names that fail ahead of the real ones on the
    daemon's PATH, a clean build of lib-user (GHC and ghc-pkg), ffi-import
    (the C toolchain, for c-lib) and main (a link) succeeds. (Last: it
    restarts the daemon and cleans.)"""
    with open("third-party/haskell/tools.bzl") as f:
        version = re.search(r"^GHC_VERSION = '([^']+)'$", f.read(), re.M).group(1)
    with tempfile.TemporaryDirectory(prefix="fake-tools-") as fake:
        for name in _TOOLS + [t + "-" + version for t in _TOOLS] + _C_TOOLS:
            path = os.path.join(fake, name)
            write(path, '#!/bin/sh\necho "$0 ran: it is on the daemon\'s PATH" >&2\nexit 1\n')
            os.chmod(path, os.stat(path).st_mode | stat.S_IXUSR)
        env = dict(os.environ, PATH=fake + ":" + os.environ["PATH"])
        buck2("kill")
        try:
            buck2("clean", env=env)
            buck2("build", "//lib-user:lib-user", "//ffi-import:ffi-import", "//main:main", env=env)
        finally:
            buck2("kill", ok=False)


def check_ghc_environment(st):
    """GHC and its subprocesses don't inherit the daemon's compiler and
    linker flags. The preprocessor checks this even outside Nix."""
    env = dict(os.environ, NIX_CFLAGS_COMPILE="-fno-such-flag", NIX_LDFLAGS="-lno_such_library")
    tool = "th-files/bt-pre"

    def check():
        replace(tool, "set -eu", 'set -eu\ntest -z "${NIX_CFLAGS_COMPILE-}${NIX_LDFLAGS-}"')
        buck2("kill")
        try:
            buck2("clean", env=env)
            for c in COMPILES:
                buck2("build", configured("//main:main", c), configured("//th-files:tool", c), env=env)
        finally:
            buck2("kill", ok=False)

    restoring(tool, check)


# The targets of check_cache: per-module compiles, package dbs and a binary's
# link (main), and a library built with --make (make-lib, below th-make-dep).
CACHE_TARGETS = ["//main:main", "//th-make-dep:th-make-dep"]


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def check_cache(st):
    """With a remote cache (bazel-remote), configured as `cabal buck2
    --cache` configures it, the rules' actions upload their results, and a
    clean build finds them all there. Without `[buck2]
    default_allow_cache_upload`, nothing is uploaded.

    th-internal-splice's static library is built and uploaded, and then
    built again after a clean and an edit to P.Use. P.Use compiles again,
    and its splice runs P.Gen. P.Gen's compile is found in the cache, so
    buck2 fetches only the P.Gen outputs that P.Use's compile has as
    inputs. The splice must still find P.Gen's code.

    The per-module compiles' dep files are in the cache too. After a clean
    and a new export of A.Base, B.M, which imports A.Mid, is found by its dep
    file. Its dep file lists A.Mid's ABI alone, which the edit leaves the
    same, though A.Base's interface is an input of its compile. Cleans the
    project and edits it, so it runs last."""
    grpc = "127.0.0.1:{}".format(free_port())
    http = "127.0.0.1:{}".format(free_port())
    cache_dir = tempfile.mkdtemp(prefix="bazel-remote-")
    log = open(os.path.join(LOG_DIR, "bazel-remote.log"), "w")
    # The limit is in GB. It is far above what the check stores, since with a
    # GHC whose libraries have debug info, the per-module tools alone are
    # about 1 GB, and evicting to fit them would lose the results that the
    # check looks for.
    server = subprocess.Popen([st.bazel_remote, "--dir", cache_dir, "--max_size", "20",
                               "--grpc_address", grpc, "--http_address", http],
                              stdout=log, stderr=subprocess.STDOUT)

    def stored():
        with urllib.request.urlopen("http://{}/status".format(http)) as r:
            return json.load(r)["NumFiles"]

    def configure(uploads):
        with open(".buckconfig.local", "w") as f:
            f.write("[buck2_re_client]\n")
            for key in ["engine_address", "action_cache_address", "cas_address"]:
                f.write("  {} = grpc://{}\n".format(key, grpc))
            f.write("  tls = false\n\n[cabal_buck2]\n  cache = true\n")
            if uploads:
                f.write("\n[buck2]\n  default_allow_cache_upload = true\n")
        # The daemon reads [buck2_re_client] as it starts.
        buck2("kill")

    try:
        for _ in range(100):
            try:
                stored()
                break
            except OSError:
                expect("bazel-remote is running (see {}/bazel-remote.log)".format(LOG_DIR), server.poll() is None)
                time.sleep(0.1)

        configure(uploads=False)
        buck2("clean")
        build(*CACHE_TARGETS)
        expect("nothing in the cache after a build without default_allow_cache_upload", stored() == 0)

        configure(uploads=True)
        buck2("clean")
        build(*CACHE_TARGETS)
        expect("results in the cache after a build", stored() > 0)

        buck2("clean")
        build(*CACHE_TARGETS)
        expect_set("actions that ran, though the cache has their results",
                   {"{} {} {}".format(t, c, i or "") for t, c, i, _ in what_ran()}, set())
        out = buck2("log", "what-ran", "--format", "json").stdout
        entries = [json.loads(line) for line in out.splitlines() if line.startswith("{")]
        cached = {IDENTITY.match(e["identity"]).group(1, 2, 3) for e in entries
                  if IDENTITY.match(e["identity"]) and e["reproducer"].get("executor", "").endswith("Cache")}
        expect("the cache supplied the module graph tool",
               any(t == "toolchains//:haskell-per-module-deps" and c == "haskell_link" for t, c, _ in cached))
        kinds = {
            "per-module compile": lambda c, i: compiles_module(c, i),
            "--make compile": lambda c, i: c == "haskell_compile" and not compiles_module(c, i),
            "module graph": lambda c, i: c == "haskell_deps",
            "package db": lambda c, i: c == "haskell_package",
            "link": lambda c, i: c == "haskell_link",
        }
        expect_set("kinds of action found in the cache",
                   {k for k, is_kind in kinds.items() if any(is_kind(c, i) for _, c, i in cached)}, set(kinds))

        def splice_from_cached_module():
            buck2("clean")
            build("//th-internal-splice:static-main")
            buck2("clean")
            append("th-internal-splice/P/Use.hs", "\n-- An edit that doesn't change P.Use's code.\n")
            build("//th-internal-splice:static-main")
            expect_set("modules compiled after an edit to P.Use, with the cache",
                       compiled_modules(what_ran()), {"static:P.Use"})
            expect_output("//th-internal-splice:static-main", "after an edit to P.Use, with the cache", "42")
        restoring("th-internal-splice/P/Use.hs", splice_from_cached_module)

        buck2("clean")
        # Earlier checks may have edited A.Base's exports already.
        replace("lib/A/Base.hs", "module A.Base (", "module A.Base (baseCache, ")
        append("lib/A/Base.hs", "\nbaseCache :: Int\nbaseCache = 3\n")
        build(*CACHE_TARGETS)
        expect_set("modules compiled after a new export of A.Base, with the cache",
                   compiled_modules(what_ran()), {"lib:A.Base", "lib:A.Mid"})
        out = buck2("log", "what-ran", "--format", "json").stdout
        by_dep_file = set()
        for line in out.splitlines():
            if not line.startswith("{"):
                continue
            entry = json.loads(line)
            m = IDENTITY.match(entry["identity"])
            if m and entry["reproducer"].get("executor") == "ReDepFileCache":
                by_dep_file.add(target_name(m.group(1)) + ":" + module_name(m.group(3) or ""))
        expect("B.M found in the cache by its dep file (found so: {})".format(sorted(by_dep_file)), "lib-user:B.M" in by_dep_file)
    finally:
        if os.path.exists(".buckconfig.local"):
            os.remove(".buckconfig.local")
        buck2("kill", ok=False)
        server.terminate()
        server.wait()
        log.close()

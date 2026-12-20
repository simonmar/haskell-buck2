"""What the checks (see check.py) share: running buck2, reading what the
rules decided from its logs, naming buck-out paths, and comparing what a
check finds with what it expects."""

import functools
import glob
import json
import os
import re
import subprocess
import sys

MAIN_TARGETS = ["//lib:lib", "//lib-user:lib-user", "//th-gen:th-gen", "//th-local-splice:th-local-splice", "//th-local-splice:show", "//th-prebuilt-splice:th-prebuilt-splice", "//th-make-dep:th-make-dep", "//th-make-dep:mkrun", "//ffi-import:ffi-import", "//make-between:t", "//boot-cycle:boot-cycle", "//main:main", "//reexport:reexport", "//reexport-user:reexport-user", "//flat-sources:flat-sources"]
# Targets whose modules use explicit level imports. Only GHC 9.14 and later
# have them, so the checks only build these targets with those GHCs.
ELI_TARGETS = ["//eli:eli", "//eli-reexport:eli-reexport", "//eli-persist:eli-persist"]

LOG_DIR = "buck-logs"


def _tools_flag(name):
    """Whether `name` is True in the test project's tools.bzl, where
    gen_prebuilt.py records facts about the GHC under test. It is True if
    the file doesn't say."""
    try:
        with open("third-party/haskell/tools.bzl") as f:
            return "{} = False".format(name) not in f.read()
    except FileNotFoundError:
        return True


# Whether the GHC under test can build shared libraries, and whether it is
# itself dynamically linked, so that its interpreter loads dynamic objects.
SHARED_LIBRARIES = _tools_flag("GHC_SHARED_LIBRARIES")
DYNAMIC_GHC = _tools_flag("GHC_DYNAMIC")

# The link styles of dev mode's compiles and of opt mode's static ones, which
# name their actions and output directories. On macOS code is always
# position-independent, so both are static_pic. A GHC that can't build
# shared libraries builds everything static.
DEV_STYLE = "static_pic" if sys.platform == "darwin" else "shared" if SHARED_LIBRARIES else "static"
OPT_STATIC_STYLE = "static_pic" if sys.platform == "darwin" else "static"

# The link style of the package that a library's dependents compile against
# in dev mode. It names the conf file of the library's package db.
PACKAGE_STYLE = "shared" if SHARED_LIBRARIES else DEV_STYLE

# The link style and the action identifier of a dev mode compile of a
# library that is built on its own. The link style names the compile's
# output directories. On macOS, dev mode builds static_pic, and the compile
# also makes the shared variant's objects with -dynamic-too, so the
# identifier is "static_pic+shared". Elsewhere, dev mode builds only the
# shared variant, so both are "shared". A GHC that can't build shared
# libraries builds the library static_pic.
DEV_LIBRARY_STYLE = "static_pic" if sys.platform == "darwin" or not SHARED_LIBRARIES else "shared"
DEV_LIBRARY_COMPILE = DEV_LIBRARY_STYLE + "+shared" if sys.platform == "darwin" and SHARED_LIBRARIES else DEV_LIBRARY_STYLE

# The identifier of an opt mode static compile that also makes the shared
# variant's objects with -dynamic-too, such as that of a library that is
# built both ways.
OPT_STATIC_DYNAMIC_TOO = OPT_STATIC_STYLE + "+shared" if SHARED_LIBRARIES else OPT_STATIC_STYLE


class CheckFailed(Exception):
    pass


class Skipped(Exception):
    """Raised by a check of what this platform doesn't have."""



# --- Running buck2 ---------------------------------------------------------

_run_count = 0


def buck2(*args, ok=True, env=None):
    """Runs buck2 with the args, saving its output under LOG_DIR. Fails the
    check if `ok` and buck2 fails. `env` is the environment of buck2, and so
    of the daemon if this command starts one."""
    global _run_count
    _run_count += 1
    os.makedirs(LOG_DIR, exist_ok=True)
    log = os.path.join(LOG_DIR, "{:02d}-{}.log".format(_run_count, args[0]))
    p = subprocess.run(["buck2", *args], capture_output=True, text=True, env=env)
    with open(log, "w") as f:
        f.write("$ buck2 " + " ".join(args) + "\n" + p.stdout + p.stderr)
    if ok and p.returncode != 0:
        raise CheckFailed("`buck2 {}` failed (see {}):\n{}".format(" ".join(args), log, tail(p.stderr)))
    return p


def tail(text, n=30):
    return "\n".join(text.splitlines()[-n:])


def build(*targets, mode=None, keep_going=False):
    args = ["build"] + (["-m", mode] if mode else []) + (["--keep-going"] if keep_going else []) + list(targets)
    return buck2(*args, ok=not keep_going)


# How a fixture with `compile_granularity = COMPILE_GRANULARITY` is compiled (see
# project/compile/BUCK.fixture).
COMPILES = ["per-module", "make"]


def configured(target, compile="per-module", mode=None):
    """The target with the modifiers that build it in the build mode, and
    compiled per-module or with --make. buck2 doesn't take -m together with
    a target's modifiers, so the mode is a modifier too."""
    modifiers = ([mode] if mode else []) + (["//compile:make"] if compile == "make" else [])
    return target + ("?" + "+".join(modifiers) if modifiers else "")


def expect_output(target, when, value, mode=None):
    out = buck2("run", *(["-m", mode] if mode else []), target).stdout.strip()
    expect("{} should print {} {}; it printed {}".format(target, value, when, out), out == value)


IDENTITY = re.compile(r"^(\S+) \(cfg:[^)]*\) \((\S+)(?: (.+))?\)$")


def what_ran_entries():
    """The entries of `buck2 log what-ran` for the last build, as JSON."""
    out = buck2("log", "what-ran", "--format", "json").stdout
    return [json.loads(line) for line in out.splitlines() if line.startswith("{")]


def what_ran(entries=None):
    """The actions that the last build ran, or those in the given what-ran
    entries, as (target, category, identifier, command) tuples. The target
    has no cell, as in "th-local-splice:th-local-splice".

    This leaves out the actions that buck2 didn't run, because their dep
    files showed they were up to date or because it found their results in a
    cache, though what-ran lists those too. It also leaves out the start of a
    persistent worker, which what-ran lists as an entry for the first action
    that buck2 sent to the worker."""
    actions = []
    for entry in (what_ran_entries() if entries is None else entries):
        m = IDENTITY.match(entry["identity"])
        executor = entry["reproducer"].get("executor", "")
        if not m or executor.endswith("Cache") or executor == "WorkerInit":
            continue
        target = m.group(1).split("//", 1)[1].lstrip(":")
        cmd = entry.get("reproducer", {}).get("details", {}).get("command", [])
        actions.append((target, m.group(2), m.group(3), cmd))
    return actions


def module_of(entry):
    """The module of a what-ran entry, as "target-name:Module"."""
    m = IDENTITY.match(entry["identity"])
    return target_name(m.group(1)) + ":" + module_name(m.group(3))


def module_name(identifier):
    """The module of a per-module compile's identifier, which is
    "variant/Module"."""
    return identifier.rsplit("/", 1)[-1]


def is_module_compile(entry):
    """Whether a what-ran entry is a per-module compile."""
    m = IDENTITY.match(entry["identity"])
    return m is not None and compiles_module(m.group(2), m.group(3))


def compiles_module(category, identifier):
    """Whether an action is a per-module compile: a compile whose identifier
    names a module as well as the variant, as "variant/Module"."""
    return category == "haskell_compile" and "/" in (identifier or "")


def compiled_modules(actions):
    """The per-module compiles that ran, as "target-name:Module"."""
    return {target_name(t) + ":" + module_name(i) for t, c, i, _ in actions if compiles_module(c, i)}


def compiled(actions):
    """The compiles that ran: a per-module one as "target-name:Module", one
    with --make as "target-name"."""
    names = set()
    for t, c, i, _ in actions:
        if compiles_module(c, i):
            names.add(target_name(t) + ":" + module_name(i))
        elif c == "haskell_compile":
            names.add(target_name(t))
    return names


def target_name(target):
    return target.split(":")[-1]


def failed_compiles(output):
    """The modules whose compiles failed in a build, as "target-name:Module",
    from the "Action failed" lines of buck2's output."""
    return {target_name(t) + ":" + m for t, m in re.findall(r"Action failed: (\S+) \(cfg:[^)]*\) \(haskell_compile \S+/(\S+)\)", output)}


def dep_file(target, category, identifier, mode=None):
    """The entries of an action's dep file (its tagged inputs that it read),
    by short name, and its untagged inputs, by short name."""
    args = ["audit", "dep-files"] + (["-m", mode] if mode else []) + ["root" + target, category, identifier]
    out = buck2(*args).stdout
    tagged, untagged = set(), set()
    for line in out.splitlines():
        parts = line.split("\t")
        if len(parts) != 2:
            continue
        (untagged if parts[0] == "untagged" else tagged).add(short(parts[1]))
    return tagged, untagged


def raw_dep_file(package, name, node):
    """The entries of a per-module compile's dep file as its action wrote
    them, by short name."""
    # A dep file's path is made from its contents, so each version the
    # action has written is still there. The last one written is the
    # compile's current dep file.
    paths = glob.glob("buck-out/v2/art/root/{}/__{}__/__action___*/*/per-module-{}/dep/{}.dep".format(package, name, DEV_LIBRARY_STYLE, node))
    if not paths:
        raise CheckFailed("no dep file of {}:{} {}".format(package, name, node))
    with open(max(paths, key=os.path.getmtime)) as f:
        return {short(line.strip()) for line in f if line.strip()}


def index_files(target, *config, compile="per-module"):
    """The names of the .hie files in the target's index (HaskellIndexInfo).
    BXL doesn't take a target's modifiers, so index.bxl adds --make's
    itself."""
    args = ["--target", target] + (["--make", "true"] if compile == "make" else [])
    path = buck2("bxl", *config, "//index.bxl:index", "--", *args).stdout.strip().splitlines()[-1]
    hie = set()
    for root, _, files in os.walk(path, followlinks=True):
        hie |= {f for f in files if f.endswith(".hie")}
    return hie


# --- Naming buck-out paths ---------------------------------------------------


# A target's output directory: buck-out/v2/art/root/<configuration hash>/
# <package>/__<name>__/ for an output at a fixed path, and buck-out/v2/art/
# root/<package>/__<name>__/<content hash>/ for one whose path is made from
# its contents.
OWN = r"buck-out/v2/art/root/(?:[0-9a-f]{16}/)?(?:[^ ]*/)?__([^/]+)__/(?:[0-9a-f]{16}/)?"


SHORT_NAMES = [
    # A module's outputs: lib:A.Mid.abi, boot-cycle:Cyc.B.abi-boot.
    (OWN + r"per-module-[^/]+/out/(.+)\.([a-z_]+(?:-boot)?)$", lambda m: "{}:{}.{}".format(m[1], m[2].replace("/", "."), m[3])),
    (OWN + r"per-module-[^/]+/out$", lambda m: m[1] + ":out"),
    (OWN + r"db-early-[^/]+(/.*)?$", lambda m: m[1] + ":early"),
    (OWN + r"db-nolib-[^/]+(/.*)?$", lambda m: m[1] + ":nolib"),
    (OWN + r"db-[^/]+(/.*)?$", lambda m: m[1] + ":final"),
    (OWN + r"hi-[^/]+$", lambda m: m[1] + ":hi"),
    (OWN + r"lib-[^/]+/.*$", lambda m: m[1] + ":lib"),
    # A prebuilt library's own package db: prebuilt:base.
    (r"buck-out/v2/art/third-party-haskell/(?:[0-9a-f]{16}/)?__([^/]+)__/(?:[0-9a-f]{16}/|aquery_placeholder/)?db$", lambda m: "prebuilt:" + m[1]),
]


def db_names(paths):
    """The short names of a compile's package dbs, with the prebuilt
    libraries' dbs as the one name `prebuilt`, since the checks of which
    dbs a compile gets are about the other libraries."""
    return {"prebuilt" if n.startswith("prebuilt:") else n for n in map(short, paths)}


def short(path):
    for pattern, name in SHORT_NAMES:
        m = re.match(pattern, path)
        if m:
            return name(m)
    return path


# --- Reading a per-module compile's command line -----------------------------


def parse_compile(cmd):
    """The parts of a per-module compile's request that the rules decide,
    such as the package dbs and the interface directories. The request is
    the same whether it goes to the worker or to the compile tool."""
    args = cmd[cmd.index("--request"):]
    sep = args.index("--")
    script, rest = args[:sep], args[sep + 1:]
    session = rest[:rest.index("--")]
    hidirs = {short(a[len("--unit-hidir="):].split("=", 1)[1]) for a in script if a.startswith("--unit-hidir=")}
    dbs = db_names(session[n + 1] for n, a in enumerate(session) if a == "-package-db")
    units = [session[n + 1] for n, a in enumerate(session) if a == "-this-unit-id"]
    return {"dbs": dbs, "hidirs": hidirs, "unit": units[-1] if units else None}


def find_compile(actions, target, module):
    for t, c, i, cmd in actions:
        if target_name(t) == target and compiles_module(c, i) and module_name(i) == module:
            return parse_compile(cmd)
    raise CheckFailed("no compile of {}:{} in the build".format(target, module))


# --- Assertions ----------------------------------------------------------------


def parse_conf(text):
    """The fields of a package's .conf, each a list of its comma-separated
    values."""
    fields, key = {}, None
    for line in text.splitlines():
        m = re.match(r"^([\w-]+):\s*(.*)$", line)
        if m:
            key = m.group(1)
            fields[key] = [v.strip() for v in m.group(2).split(",") if v.strip()]
    return fields


def expect_set(what, actual, expected):
    actual, expected = set(actual), set(expected)
    if actual != expected:
        raise CheckFailed("{}:\n  missing:    {}\n  unexpected: {}\n  (actual:    {})".format(
            what, sorted(expected - actual) or "-", sorted(actual - expected) or "-", sorted(actual)))


def expect(what, cond):
    if not cond:
        raise CheckFailed(what)


# --- Editing sources ------------------------------------------------------------


def append(path, text):
    with open(path, "a") as f:
        f.write(text)


def restoring(path, check):
    """Runs check, then puts back the file at path as it was, so that later
    checks find the source they expect."""
    with open(path) as f:
        original = f.read()
    try:
        check()
    finally:
        with open(path, "w") as f:
            f.write(original)


def replace(path, old, new):
    with open(path) as f:
        s = f.read()
    expect("{} contains {!r}".format(path, old), old in s)
    with open(path, "w") as f:
        f.write(s.replace(old, new))


def write(path, text):
    os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
    with open(path, "w") as f:
        f.write(text)


# --- What the checks share -------------------------------------------------------

class State:
    def __init__(self, bazel_remote=None, eli=False, worker=False, external_interpreter=False, haddock_reads_interfaces=False, accept_golden=False):
        self.bazel_remote = bazel_remote
        self.eli = eli
        # Whether haddock can read docs from interfaces (--no-compilation),
        # which it can from GHC 9.12.
        self.haddock_reads_interfaces = haddock_reads_interfaces
        self.worker = worker
        self.external_interpreter = external_interpreter
        self.accept_golden = accept_golden
        self.targets = MAIN_TARGETS + (ELI_TARGETS if eli else [])
        self.entries = None
        self.actions = None


def known_failure(issue, when=None):
    """Marks a check that fails because of a known bug in the rules (`issue`
    says which). If `when` is given, the mark applies only to the runs for
    whose State `when` returns true. check.py reports a marked check's
    failure as XFAIL, without failing the run, and fails the run if the
    check passes, so that its mark is taken off once the bug is fixed."""

    def mark(check):
        check.known_failure = issue
        check.known_failure_when = when
        return check

    return mark


def needs_dynamic_ghc(reason):
    """Skips a check in the runs whose GHC isn't dynamically linked.
    `reason` says why the check can't run with one."""

    def wrap(check):
        @functools.wraps(check)
        def run(st):
            if not DYNAMIC_GHC:
                raise Skipped(reason)
            return check(st)

        return run

    return wrap


def static_ghc_failure(issue):
    """known_failure for the runs whose GHC isn't dynamically linked (see
    DYNAMIC_GHC)."""
    return known_failure(issue, when=lambda st: not DYNAMIC_GHC)

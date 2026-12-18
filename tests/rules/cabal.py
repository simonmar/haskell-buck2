"""Checks of the targets that cabal.bzl generates from a build spec, for the
packages under cabal-*/ in the project."""

import difflib
import json
import os

from harness import CheckFailed, buck2

GOLDEN_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), "golden")


def render(value, indent=""):
    """JSON, with each list of strings on one line, so that a golden file is
    short enough to read and its diffs show which flags changed."""
    inner = indent + "  "
    if isinstance(value, dict) and value:
        items = [inner + json.dumps(k) + ": " + render(v, inner) for k, v in sorted(value.items())]
        return "{\n" + ",\n".join(items) + "\n" + indent + "}"
    if isinstance(value, list) and value and not all(isinstance(v, str) for v in value):
        return "[\n" + ",\n".join(inner + render(v, inner) for v in value) + "\n" + indent + "]"
    return json.dumps(value)


def check_cabal_targets(st):
    """The targets that cabal.bzl generates from cabal-example's spec have
    the attributes in golden/cabal-example.json. Only the attributes that
    differ from their defaults are compared. With --accept-golden, the file
    is rewritten with the targets as they are instead, for a change to
    cabal.bzl (or the rules) that changes them on purpose."""
    targets = json.loads(buck2("targets", "//cabal-example:", "--output-basic-attributes").stdout)
    actual = render(sorted(targets, key=lambda t: t["name"])) + "\n"
    path = os.path.join(GOLDEN_DIR, "cabal-example.json")
    if st.accept_golden:
        with open(path, "w") as f:
            f.write(actual)
        return
    with open(path) as f:
        expected = f.read()
    if actual != expected:
        diff = difflib.unified_diff(expected.splitlines(keepends=True), actual.splitlines(keepends=True), "golden/cabal-example.json", "generated")
        raise CheckFailed("the targets of //cabal-example: differ from the golden file (rerun with --accept-golden to update it):\n" + "".join(diff))


def check_cabal_test(st):
    """cabal-example's targets build, and its test-suite passes."""
    buck2("test", "//cabal-example:tests")


def check_cabal_hook_rules(st):
    """The pre-build rules of a package with build-type: Hooks generate
    sources of its library. The rule gen runs a build tool of the package,
    which reads a data-file of the package, and the rule count reads gen's output. Both generate modules. The rule
    cgen generates a C source, a header that the C source includes, and a
    header that the library installs, which the executable includes. The
    rules are run by the package's hooks executable, which buck2 builds."""
    out = buck2("run", "//cabal-hooks:cabal-hooks-total").stdout.strip()
    # 42 + 7, plus the 7 lines of the module Gen (two of them from the
    # data-file), plus 5 from the C source, plus 100 from the installed
    # header.
    if out != "161":
        raise CheckFailed(f"cabal-hooks-total printed {out!r}, not '161'")


def check_cabal_include_dirs(st):
    """A module can #include any file in its component's include-dirs, not
    only a C header: cabal-include's Fragment includes fragment.txt."""
    buck2("build", "//cabal-include:cabal-include")

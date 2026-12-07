#!/usr/bin/env bash
# Runs the tests of the rules (see README.md).
#
# usage: tests/rules/run.sh GHC_BIN_DIR [WORK_DIR] [-- CHECK_ARGS...]
#
# GHC_BIN_DIR has ghc and ghc-pkg. The project is copied to WORK_DIR (default:
# a new temporary directory) and built there with the buck2 on PATH; the checks
# edit its sources. With BAZEL_REMOTE set to a bazel-remote binary, check_cache
# builds with it as a remote cache. PER_MODULE_WORKER is the project's
# `[haskell] per_module_worker`: "builtin" compiles the modules in the worker
# that the toolchain builds, and "none", the default here, compiles them
# without a worker. EXTERNAL_INTERPRETER=true compiles with
# -fexternal-interpreter, in the toolchain's `[haskell] compiler_flags`. The
# buck2 daemon is killed at the end.
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo=$(cd "$here/../.." && pwd)
ghc_bin=$(cd "$1" && pwd)
shift
if [ $# -gt 0 ] && [ "$1" != "--" ]; then work=$1; shift; else work=$(mktemp -d); fi
if [ $# -gt 0 ] && [ "$1" = "--" ]; then shift; fi

project=$work/project
if [ -d "$project" ]; then (cd "$project" && buck2 kill > /dev/null 2>&1 || true); fi
rm -rf "$project"
mkdir -p "$work"
echo "project: $project"
cp -r "$here/project" "$project"
# buck2 refuses to load a cell, a package or a .bzl file through a symlink,
# so the project gets a copy of the repository rather than a link to it.
rsync -a --exclude=.git --exclude=/tests --exclude=__pycache__ "$repo/" "$project/buck2/"
worker=${PER_MODULE_WORKER:-none}
case "$worker" in
  builtin | none) ;;
  *) echo "PER_MODULE_WORKER must be builtin or none" >&2; exit 2 ;;
esac
external=${EXTERNAL_INTERPRETER:-false}
case "$external" in
  true | false) ;;
  *) echo "EXTERNAL_INTERPRETER must be true or false" >&2; exit 2 ;;
esac
printf '\n[haskell]\n  per_module_worker = %s\n' "$worker" >> "$project/.buckconfig"
if [ "$external" = true ]; then printf '  compiler_flags = -fexternal-interpreter\n' >> "$project/.buckconfig"; fi

python3 "$here/gen_prebuilt.py" "$ghc_bin/ghc" "$project/third-party/haskell"

cd "$project"
status=0
version=$("$ghc_bin/ghc" --numeric-version)
python3 "$here/check.py" --ghc-version "$version" ${BAZEL_REMOTE:+--bazel-remote "$BAZEL_REMOTE"} $([ "$worker" = builtin ] && echo --worker) $([ "$external" = true ] && echo --external-interpreter) "$@" || status=$?
buck2 kill > /dev/null 2>&1 || true
exit $status

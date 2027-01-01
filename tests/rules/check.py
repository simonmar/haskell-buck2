#!/usr/bin/env python3
"""The checks of the rules, run in the test project by run.sh.

Each check builds what it needs, reads what the rules decided from buck2
(the command lines of `buck2 log what-ran`, `buck2 audit dep-files`, the
static actions of `buck2 aquery`) and compares sets of short names (see
short() in harness.py) with what it expects, saying what is missing and what
is not expected. The checks run in order, on one project: some edit its
sources.

- per_module.py: what the per-module rules decide for each module.
- both_ways.py: what holds both per-module and with --make.
- other_rules.py: haskell_test, linking, the toolchains and a remote cache.
- cabal.py: the targets that cabal.bzl generates from a build spec.
- repl.py: the GHC sessions of the [repl] sub-targets and repl.bxl.
"""

import argparse
import sys
import time
import traceback

from both_ways import (
    check_configurations,
    check_data_dirs,
    check_diagnostics,
    check_haddock,
    check_discovered_module,
    check_external_interpreter_native_splices,
    check_external_interpreter_prof_library,
    check_header_change,
    check_cpp_include_change,
    check_th_files,
    check_preprocessor_inputs,
    check_index,
    check_local_splices,
    check_make_build,
    check_module_moved,
    check_native_library_change,
    check_native_soname_for_splices,
    check_own_module_libraries,
    check_own_boot_splices,
    check_own_native_libraries_for_splices,
    check_rts_flags,
    check_static_only_splices,
    check_th_body_change,
    check_th_boot_cycles,
    check_make_th_dbs,
    check_th_modes,
    check_toolchain_index,
    check_toolchain_th,
)
from cabal import check_cabal_hook_rules, check_cabal_include_dirs, check_cabal_targets, check_cabal_test
from harness import CheckFailed, Skipped, State
from repl import check_repl_c, check_repl_closure, check_repl_environment, check_repl_hie_bios, check_repl_home_units, check_repl_run, check_repl_splices, check_repl_targets, check_repl_unit
from other_rules import (
    check_bootstrap_toolchain,
    check_data_files,
    check_fully_static,
    check_ghc_environment,
    check_haddock_build_tools,
    check_own_rts,
    check_per_module_tool_overrides,
    check_profiled_shared_only,
    check_profiled_shared,
    check_static_dep_of_shared,
    check_library_less_conf,
    check_test_build_tools,
    check_test_labels,
    check_cache,
    check_toolchain_paths,
)
from per_module import (
    check_advice_modules_outside_worker,
    check_advice_report,
    check_advice_template_haskell,
    check_advice_unused_build_tools,
    check_binary_unit,
    check_boot,
    check_boot_cycle_inline,
    check_clean_build,
    check_cross_package_dep_file,
    check_prebuilt_db_change,
    check_new_dependency,
    check_new_dependency_below,
    check_unused_prebuilt_dependency,
    check_module_moves_between_dependencies,
    check_compile_granularity,
    check_boot_file_removed,
    check_transitive_db,
    check_cutoff_abi_base,
    check_cutoff_abi_mid,
    check_cutoff_below_make,
    check_cutoff_comment,
    check_cutoff_instances,
    check_early_db_conf,
    check_explicit_level_imports,
    check_interfaces_subtarget,
    check_main_file,
    check_local_splices_in_modes,
    check_native_splices_in_modes,
    check_own_splices_static,
    check_module_name_clash,
    check_native_libraries_in_worker,
    check_native_library_change_recompiles,
    check_opt_shared_consumer,
    check_opt_static,
    check_own_boot,
    check_plain_module_uses_early_dbs,
    check_own_native_libraries_per_module,
    check_one_session_for_prebuilt_splices,
    check_static_native_libraries,
    check_splice_depends_not_a_dependency,
    check_th_modules_dbs,
    check_external_interpreter_splices,
    check_external_interpreter_prof_splices,
    check_splice_crash,
    check_splice_global_state,
    check_splice_object,
    check_unlisted_th_dependency_fails,
    check_unlisted_th_dependency_fails_after_load,
    check_unrelated_modules,
    check_workers,
    check_worker_settings,
    check_build_tool_change,
)

CHECKS = [
    check_clean_build,
    check_workers,
    check_build_tool_change,
    check_advice_unused_build_tools,
    check_advice_template_haskell,
    check_advice_modules_outside_worker,
    check_advice_report,
    check_make_build,
    check_early_db_conf,
    check_native_libraries_in_worker,
    check_cross_package_dep_file,
    check_prebuilt_db_change,
    check_new_dependency,
    check_new_dependency_below,
    check_unused_prebuilt_dependency,
    check_module_moves_between_dependencies,
    check_compile_granularity,
    check_boot_file_removed,
    check_transitive_db,
    check_module_name_clash,
    check_plain_module_uses_early_dbs,
    check_binary_unit,
    check_th_modules_dbs,
    check_unlisted_th_dependency_fails,
    check_one_session_for_prebuilt_splices,
    check_static_native_libraries,
    check_splice_depends_not_a_dependency,
    check_unlisted_th_dependency_fails_after_load,
    check_splice_global_state,
    check_splice_object,
    check_splice_crash,
    check_local_splices,
    check_explicit_level_imports,
    check_own_module_libraries,
    check_own_boot_splices,
    check_th_boot_cycles,
    check_own_boot,
    check_main_file,
    check_rts_flags,
    check_boot,
    check_boot_cycle_inline,
    check_index,
    check_cutoff_comment,
    check_interfaces_subtarget,
    check_cutoff_abi_base,
    check_cutoff_abi_mid,
    check_native_library_change_recompiles,
    check_cutoff_instances,
    check_cutoff_below_make,
    check_unrelated_modules,
    check_opt_static,
    check_make_th_dbs,
    check_th_modes,
    check_local_splices_in_modes,
    check_native_splices_in_modes,
    check_own_splices_static,
    check_external_interpreter_splices,
    check_external_interpreter_prof_splices,
    check_opt_shared_consumer,
    check_module_moved,
    check_header_change,
    check_cpp_include_change,
    check_th_files,
    check_preprocessor_inputs,
    check_discovered_module,
    check_th_body_change,
    check_external_interpreter_native_splices,
    check_external_interpreter_prof_library,
    check_native_library_change,
    check_native_soname_for_splices,
    check_static_only_splices,
    check_own_native_libraries_for_splices,
    check_own_native_libraries_per_module,
    check_configurations,
    check_data_dirs,
    check_diagnostics,
    check_haddock,
    check_library_less_conf,
    check_test_build_tools,
    check_haddock_build_tools,
    check_data_files,
    check_own_rts,
    check_test_labels,
    check_profiled_shared_only,
    check_profiled_shared,
    check_static_dep_of_shared,
    check_fully_static,
    check_toolchain_th,
    check_toolchain_index,
    check_worker_settings,
    check_bootstrap_toolchain,
    check_per_module_tool_overrides,
    check_toolchain_paths,
    check_ghc_environment,
    check_cabal_targets,
    check_cabal_test,
    check_cabal_include_dirs,
    check_cabal_hook_rules,
    check_repl_unit,
    check_repl_run,
    check_repl_environment,
    check_repl_c,
    check_repl_home_units,
    check_repl_closure,
    check_repl_targets,
    check_repl_splices,
    check_repl_hie_bios,
    check_cache,
]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--only", action="append", help="run only this check (by name, without check_); repeatable")
    ap.add_argument("--bazel-remote", help="a bazel-remote binary, for check_cache")
    ap.add_argument("--ghc-version", required=True, help="the version of the GHC under test")
    ap.add_argument("--worker", action="store_true", help="the project compiles in a persistent worker")
    ap.add_argument("--external-interpreter", action="store_true", help="the project compiles with -fexternal-interpreter")
    ap.add_argument("--accept-golden", action="store_true", help="rewrite the golden files with what the checks that compare with them find")
    args = ap.parse_args()
    unknown = set(args.only or []) - {check.__name__[len("check_"):] for check in CHECKS}
    if unknown:
        ap.error("no such check: " + " ".join(sorted(unknown)))
    major, minor = (int(x) for x in args.ghc_version.split(".")[:2])
    st = State(bazel_remote=args.bazel_remote, eli=(major, minor) >= (9, 14), worker=args.worker, external_interpreter=args.external_interpreter, haddock_reads_interfaces=(major, minor) >= (9, 12), profiled_shared=(major, minor) >= (9, 12), accept_golden=args.accept_golden)
    failed = []
    for check in CHECKS:
        name = check.__name__[len("check_"):]
        if args.only and name not in args.only and check is not check_clean_build:
            continue
        if check is check_cache and not st.bazel_remote:
            print("SKIP   {} (no BAZEL_REMOTE)".format(name))
            continue
        if check is check_explicit_level_imports and not st.eli:
            print("SKIP   {} (GHC {})".format(name, args.ghc_version))
            continue
        start = time.time()
        skipped = None
        try:
            check(st)
            error = None
        except Skipped as e:
            error, skipped = None, str(e)
        except CheckFailed as e:
            error = str(e)
        except Exception:
            # Most likely a change to buck2's logs or the rules' command
            # lines that the harness can't read.
            error = traceback.format_exc()
        took = "{:.0f}s".format(time.time() - start)
        known = getattr(check, "known_failure", None)
        when = getattr(check, "known_failure_when", None)
        if when is not None and not when(st):
            known = None
        if skipped is not None:
            print("SKIP   {} ({})".format(name, skipped))
        elif known is not None and error is not None:
            print("XFAIL  {} ({}): {}".format(name, took, known))
        elif known is not None:
            failed.append(name)
            print("XPASS  {} ({}): it passes, so the bug it is marked with is fixed: {}".format(name, took, known))
        elif error is None:
            print("PASS   {} ({})".format(name, took))
        else:
            failed.append(name)
            print("FAIL   {} ({}): {}\n       {}".format(name, took,
                                                   check.__doc__.split("\n")[0], error.replace("\n", "\n       ")))
        sys.stdout.flush()
        if check is check_clean_build and error is not None:
            print("(the other checks need the clean build)")
            break
    print("{} failed: {}".format(len(failed), " ".join(failed)) if failed else "all passed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())

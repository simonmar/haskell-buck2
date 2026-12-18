# A pre-build rule of a Cabal package with `build-type: Hooks`: one of the
# rules that its SetupHooks.hs gives in preBuildComponentRules.
#
# `cabal buck2` computes the rules when it runs, with the package's hooks
# executable. It writes each rule's command to a file, which the hooks
# executable's runPreBuildRule hook runs. buck2 builds the hooks executable
# that runs the command, from the package's SetupHooks.hs.
#
# The command refers to files by their paths relative to the package's
# directory. So it is run in a directory laid out like the package, where the
# rule's inputs are at their paths in the package. Its outputs are written
# there too, and each of them is a sub-target of the rule, named by its path:
# ":lib-rule-gen[dist/build/autogen/Gen.hs]", for example.

def _hook_rule_impl(ctx: AnalysisContext) -> list[Provider]:
    inputs = ctx.actions.symlinked_dir("inputs", ctx.attrs.srcs)
    out = ctx.actions.declare_output("out", dir = True)

    # A rule finds the tools that it runs on PATH, by the names of their
    # executables.
    tools = {
        dep[DefaultInfo].default_outputs[0].basename: dep[DefaultInfo].default_outputs[0]
        for dep in ctx.attrs.tools
    }
    bin = ctx.actions.symlinked_dir("bin", tools)

    # A tool that the project builds may read its own data files, through
    # the <pkg>_datadir variables that its Paths_<pkg> module reads. The
    # tool is run directly, not through the wrapper script that `buck2 run`
    # uses, so the action sets those variables itself, as a compile does.
    # They are made absolute, because the command runs in another directory.
    data_dirs = [
        cmd_args(name, dep[DefaultInfo].default_outputs[0])
        for name, dep in ctx.attrs.data_dirs.items()
    ]

    # The command runs in a copy of the inputs, because it writes its outputs
    # among them. Cabal makes the build directory and the autogen directories
    # before it runs a rule, and a command may expect them to exist. So the
    # directories of the outputs are made first. The hooks executable reads
    # the command from file descriptor 3. It would write a result to file
    # descriptor 4, but runPreBuildRule has none.
    script = "\n".join([
        "set -eu",
        'abs() { echo "$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"; }',
        'inputs="$(abs "$1")"; command="$(abs "$2")"; out="$3"; bin="$(abs "$4")"; hooks="$(abs "$5")"',
        "shift 5",
        'ndirs="$1"; shift',
        'while [ "$ndirs" -gt 0 ]; do export "$1=$(abs "$2")"; shift 2; ndirs=$((ndirs - 1)); done',
        'mkdir -p "$out"; out="$(abs "$out")"',
        'work="$(mktemp -d)"; trap \'rm -rf "$work"\' EXIT',
        'cp -RL "$inputs/." "$work/"',
        'cd "$work"',
        'for f in "$@"; do mkdir -p "$(dirname "$f")"; done',
        'PATH="$bin:$PATH" "$hooks" 3 4 runPreBuildRule 3<"$command" 4>/dev/null',
        'for f in "$@"; do mkdir -p "$out/$(dirname "$f")"; cp "$f" "$out/$f"; done',
    ])
    ctx.actions.run(
        cmd_args(
            "sh",
            "-c",
            script,
            "--",
            inputs,
            ctx.attrs.command,
            out.as_output(),
            bin,
            ctx.attrs.hooks[RunInfo],
            str(len(data_dirs)),
            data_dirs,
            ctx.attrs.outputs,
        ),
        category = "hook_rule",
    )
    return [DefaultInfo(
        default_output = out,
        sub_targets = {f: [DefaultInfo(default_output = out.project(f))] for f in ctx.attrs.outputs},
    )]

hook_rule = rule(
    impl = _hook_rule_impl,
    attrs = {
        "command": attrs.source(),
        # The directories of data files that the tools read, by the
        # environment variables that point to them.
        "data_dirs": attrs.dict(attrs.string(), attrs.dep(), sorted = False, default = {}),
        "hooks": attrs.exec_dep(providers = [RunInfo]),
        # Relative to the package's directory.
        "outputs": attrs.list(attrs.string()),
        # The rule's inputs, by their paths relative to the package's
        # directory.
        "srcs": attrs.dict(attrs.string(), attrs.source()),
        "tools": attrs.list(attrs.exec_dep(), default = []),
    },
)

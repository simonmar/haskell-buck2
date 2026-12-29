{
  description = "haskell-buck2: buck2 rules for Haskell";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

  outputs = { self, nixpkgs }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" "x86_64-darwin" "aarch64-darwin" ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
      # Keep in step with tested-with in
      # prelude/haskell/tools/worker/buck2-ghc-worker.cabal and the matrices of
      # .github/workflows/buck2-ghc-worker.yml and rules.yml.
      ghcs = [ "ghc967" "ghc984" "ghc9103" "ghc9124" "ghc9141" ];
      # What tests/rules/run.sh needs besides GHC. clang: the C compiler of
      # buck2's default C toolchain. bazel-remote: the remote cache of
      # check_cache (BAZEL_REMOTE).
      testTools = pkgs: [ pkgs.buck2 pkgs.python3 pkgs.clang pkgs.bazel-remote pkgs.rsync ]
        ++ pkgs.lib.optional pkgs.stdenv.hostPlatform.isLinux (pkgs.lib.getBin pkgs.llvmPackages.llvm);
    in
    {
      checks = forAllSystems (pkgs:
        let
          inherit (nixpkgs) lib;
          inherit (pkgs.haskell.lib.compose) appendConfigureFlags doBenchmark doCheck enableSharedExecutables overrideCabal;
          clean = src: lib.cleanSourceWith {
            inherit src;
            filter = path: type: !(lib.hasPrefix "dist-" (baseNameOf path) || baseNameOf path == "buck-out");
          };
          # We don't care about tests or dependencies here, to keep things light as these are mostly not cached by upstream.
          packages = ghc: pkgs.haskell.packages.${ghc}.override {
            overrides = self: super: {
              mkDerivation = args: super.mkDerivation (args // { doCheck = false; doHaddock = false; });
            };
          };
          # The worker's package. Some of its modules are links to those of
          # the rules' GHC-API tools, so the source includes those too.
          workerSrc = clean (lib.fileset.toSource {
            root = ./.;
            fileset = lib.fileset.unions [ ./prelude/haskell/tools/worker ./prelude/haskell/tools/ghc-api ];
          });
          # The tests run the worker that they were built with. Unlike `cabal
          # test`, `Setup test` doesn't put the worker on PATH, so preCheck
          # points BUCK2_GHC_WORKER at it. The cabal file links the worker
          # dynamically (-dynamic), so it needs the rpath of its installed
          # library, rather than the build's.
          worker = ghc:
            overrideCabal (old: { preCheck = (old.preCheck or "") + "export BUCK2_GHC_WORKER=$PWD/dist/build/buck2-ghc-worker/buck2-ghc-worker\n"; })
              (appendConfigureFlags [ "--ghc-option=-Werror" ]
                (enableSharedExecutables (doCheck (doBenchmark (overrideCabal (old: { src = workerSrc; postUnpack = "sourceRoot+=/prelude/haskell/tools/worker"; })
                  ((packages ghc).callCabal2nix "buck2-ghc-worker" "${workerSrc}/prelude/haskell/tools/worker" { }))))));
          # The tests run inside a file system laid out as on most Linux
          # systems, with /usr/bin/env, which the build sandbox lacks. buck2
          # runs some programs through scripts that start with
          # `#!/usr/bin/env bash`, such as the launcher of an sh_binary.
          fhs = pkgs.buildFHSEnv {
            name = "rules-tests-fhs";
            targetPkgs = p: [ p.coreutils p.bash ];
            runScript = "bash";
          };
          rules = ghc: withWorker: withExternal: rulesWith {
            name = ghc;
            compiler = pkgs.haskell.compiler.${ghc};
            inherit withWorker withExternal;
          };
          rulesWith = { name, compiler, withWorker ? false, withExternal ? false, fullyStatic ? false }:
            pkgs.runCommandCC "rules-tests-${lib.optionalString withWorker "worker-"}${lib.optionalString withExternal "ext-"}${name}"
            {
              nativeBuildInputs = testTools pkgs;
              BAZEL_REMOTE = "${pkgs.bazel-remote}/bin/bazel-remote";
              PER_MODULE_WORKER = if withWorker then "builtin" else "none";
              EXTERNAL_INTERPRETER = if withExternal then "true" else "false";
              src = clean (lib.cleanSourceWith {
                src = ./.;
                filter = path: type: !(lib.hasPrefix (toString ./.github) path);
              });
            } ''
            export HOME=$TMPDIR
            # The buck2 daemon reads them as it starts, though nothing here
            # goes to the network.
            export SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt
            cp -r $src repo
            chmod -R u+w repo
            cd repo
            patchShebangs tests
            ${lib.optionalString fullyStatic ''
              export PATH=${pkgs.pkgsMusl.stdenv.cc}/bin:$PATH
              export STATIC_GMP=${pkgs.pkgsStatic.gmp}
            ''}
            ${fhs}/bin/rules-tests-fhs tests/rules/run.sh ${compiler}/bin $TMPDIR/work ${lib.optionalString fullyStatic "-- --only fully_static"}
            touch $out
          '';
        in
        lib.listToAttrs (lib.concatMap (ghc: [
          { name = "worker-${ghc}"; value = worker ghc; }
        ] ++ lib.optionals pkgs.stdenv.isLinux [
          # We only run the rules tests on linux currently
          { name = "rules-${ghc}"; value = rules ghc false false; }
          { name = "rules-worker-${ghc}"; value = rules ghc true false; }
          { name = "rules-ext-${ghc}"; value = rules ghc false true; }
          { name = "rules-worker-ext-${ghc}"; value = rules ghc true true; }
        ]) ghcs)
        // lib.optionalAttrs (pkgs.stdenv.hostPlatform.system == "x86_64-linux") {
          rules-fully-static = rulesWith {
            name = "fully-static";
            compiler = pkgs.pkgsMusl.haskell.compiler.ghc984Binary;
            fullyStatic = true;
          };
        });

      devShells = forAllSystems (pkgs:
        let
          shell = ghc: pkgs.mkShell {
            packages = [ pkgs.haskell.compiler.${ghc} pkgs.cabal-install ] ++ testTools pkgs;
            BAZEL_REMOTE = "${pkgs.bazel-remote}/bin/bazel-remote";
          };
        in
        nixpkgs.lib.genAttrs ghcs shell // { default = shell "ghc9124"; });
    };
}

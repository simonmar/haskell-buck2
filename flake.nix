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
      # The release of buck2 that version.bzl names.
      versionBzl = builtins.readFile ./version.bzl;
      bzlString = name:
        let m = builtins.match ".*\n${name} = \"([^\"]*)\"\n.*" versionBzl;
        in if m == null then throw "flake.nix: version.bzl has no ${name}" else builtins.head m;
      buck2Release = bzlString "BUCK2_RELEASE";
      # The hashes of the release's buck2 binaries. When version.bzl names a
      # new release, replace them. For each platform, get the new hash with
      #   nix store prefetch-file https://github.com/facebook/buck2/releases/download/RELEASE/buck2-TARGET.zst
      buck2Binaries = {
        release = "2026-12-01";
        aarch64-darwin = { target = "aarch64-apple-darwin"; hash = "sha256-S8XMu5u1NiORtQCXNeavsw9Zs7IkB92vWBm1ZtZ4+Tc="; };
        aarch64-linux = { target = "aarch64-unknown-linux-gnu"; hash = "sha256-Zaymrfrm1WZC6rWe7x9c1p8Ujo+L7y62AaCWNnR4Kh8="; };
        x86_64-linux = { target = "x86_64-unknown-linux-gnu"; hash = "sha256-vugRe3kLa/OfbJSuLE46EQXblAwv1O3i6GJLNKyw2Og="; };
      };
      # nixpkgs's buck2, with the binary of the release that version.bzl
      # names. nixpkgs can lag behind buck2's releases, so the flake doesn't
      # rely on it having this one. The other binaries of nixpkgs's package
      # (rust-project and starlark_fmt) aren't needed here.
      buck2 = pkgs:
        assert buck2Binaries.release == buck2Release
          || throw "flake.nix: buck2Binaries has the hashes of buck2 ${buck2Binaries.release}, but version.bzl names ${buck2Release}";
        let binary = buck2Binaries.${pkgs.stdenv.hostPlatform.system}
          or (throw "flake.nix: buck2 has no release binary for ${pkgs.stdenv.hostPlatform.system}");
        in pkgs.buck2.overrideAttrs {
          version = buck2Release;
          srcs = [
            (pkgs.fetchurl {
              url = "https://github.com/facebook/buck2/releases/download/${buck2Release}/buck2-${binary.target}.zst";
              inherit (binary) hash;
            })
          ];
          installPhase = ''
            runHook preInstall
            install -D buck2* $out/bin/buck2
            runHook postInstall
          '';
        };
      # What tests/rules/run.sh needs besides GHC. clang: the C compiler of
      # buck2's default C toolchain. bazel-remote: the remote cache of
      # check_cache (BAZEL_REMOTE).
      testTools = pkgs: [ (buck2 pkgs) pkgs.python3 pkgs.clang pkgs.bazel-remote ];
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
          rules = ghc: withWorker: withExternal: pkgs.runCommandCC "rules-tests-${lib.optionalString withWorker "worker-"}${lib.optionalString withExternal "ext-"}${ghc}"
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
            ${fhs}/bin/rules-tests-fhs tests/rules/run.sh ${pkgs.haskell.compiler.${ghc}}/bin $TMPDIR/work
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
        ]) ghcs));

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

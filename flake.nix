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
      testTools = pkgs: [ pkgs.buck2 pkgs.python3 pkgs.clang pkgs.bazel-remote pkgs.rsync ];
      # A GHC that is itself statically linked and can't build shared
      # libraries. We use GHC's fully static Alpine bindist, configured
      # against nixpkgs' musl toolchain. 
      #
      # Its interpreter runs pure code, but currently crashes on code that 
      # calls into libc, such as a splice that reads a file, or GHCi printing a value.
      # To load the boot packages, the interpreter loads libc.a, which it
      # finds through staticCc, into a process that already has a libc
      # linked in. That second libc is the likely cause. 
      ghcStatic = pkgs: pkgs.stdenvNoCC.mkDerivation rec {
        pname = "ghc-static";
        version = "9.12.4";
        src = pkgs.fetchurl {
          url = "https://downloads.haskell.org/~ghc/${version}/ghc-${version}-x86_64-alpine3_12-linux-static-int_native.tar.xz";
          hash = "sha256-WzbOnMU9kmFtePXM+WyEknT4p/Wl3fglvYB7EwyQypc=";
        };
        nativeBuildInputs = [ (staticCc pkgs) pkgs.gnumake pkgs.perl pkgs.python3 ];
        configurePhase = let cc = staticCc pkgs; in ''
          runHook preConfigure
          ./configure --prefix=$out \
            CC=${cc}/bin/gcc CXX=${cc}/bin/g++ LD=${cc.bintools}/bin/ld \
            AR=${cc.bintools}/bin/ar RANLIB=${cc.bintools}/bin/ranlib NM=${cc.bintools}/bin/nm
          runHook postConfigure
        '';
        buildPhase = "true";
        installPhase = ''
          runHook preInstall
          make install
          runHook postInstall
        '';
        # The programs are static, so there is nothing to patch, and
        # stripping the libraries would remove what GHC's own linker needs.
        dontPatchELF = true;
        dontStrip = true;
      };
      staticCc = pkgs: pkgs.pkgsMusl.stdenv.cc;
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
          rules = ghc: rulesWith ghc "${pkgs.haskell.compiler.${ghc}}/bin" "";
          # Runs the rules tests with the GHC in `ghcBin`. `pathPrefix` goes
          # first on the PATH, where tests/rules/run.sh finds the C
          # toolchain. It is a directory followed by a colon, or empty.
          rulesWith = name: ghcBin: pathPrefix: withWorker: withExternal: pkgs.runCommandCC "rules-tests-${lib.optionalString withWorker "worker-"}${lib.optionalString withExternal "ext-"}${name}"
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
            export PATH=${pathPrefix}$PATH
            ${fhs}/bin/rules-tests-fhs tests/rules/run.sh ${ghcBin} $TMPDIR/work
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
          # The rules tests with a static GHC (see ghcStatic). Its bindist
          # exists only for x86_64 Linux.
          rules-static-ghc9124 = rulesWith "static-ghc9124" "${ghcStatic pkgs}/bin" "${staticCc pkgs}/bin:" false false;
          rules-worker-static-ghc9124 = rulesWith "static-ghc9124" "${ghcStatic pkgs}/bin" "${staticCc pkgs}/bin:" true false;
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

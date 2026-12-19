{ ... }:
{
  perSystem =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      src = lib.cleanSourceWith {
        src = ../.. + "/rust";
        filter = name: type: baseNameOf (toString name) != "target";
      };

      pname = "teslamate-rust";
      version = lib.trim (builtins.readFile ../../VERSION);

      teslamate-rust = pkgs.rustPlatform.buildRustPackage {
        inherit pname version src;
        cargoLock = {
          lockFile = ../.. + "/rust/Cargo.lock";
        };
        # The source above is rust/ only; the legal files live in the repository root.
        # Explicit target names, because store paths carry a hash prefix.
        postInstall = ''
          install -Dm444 ${../../NOTICE} $out/share/doc/teslamate-rust/NOTICE
          install -Dm444 ${../../LICENSE} $out/share/doc/teslamate-rust/LICENSE
        '';
        meta.license = lib.licenses.agpl3Plus;
        # build.rs reads ../VERSION, which lies outside the rust/ source.
        postUnpack = ''
          cp ${../../VERSION} $sourceRoot/../VERSION
        '';
      };

      # Same source, deps and toolchain as the package; the build phase runs
      # clippy instead of cargo build and the derivation produces no output.
      teslamate-rust-clippy = teslamate-rust.overrideAttrs (old: {
        pname = "${pname}-clippy";
        nativeBuildInputs = old.nativeBuildInputs ++ [ pkgs.clippy ];
        buildPhase = ''
          runHook preBuild
          cargo clippy --all-targets --all-features -- -D warnings
          runHook postBuild
        '';
        doCheck = false;
        installPhase = "touch $out";
      });

      # cargo outside a Nix build: every crate comes from the directory the
      # package build uses, and cargo never opens a network connection.
      cargoConfig = pkgs.writeText "cargo-config.toml" (
        ''
          [source.crates-io]
          replace-with = "vendored-sources"

          [source.vendored-sources]
          directory = "${teslamate-rust.cargoDeps}"

          [net]
          offline = true
        ''
        # On macOS a Nix build gets two things from its build environment that
        # are missing outside one. rustc links against libiconv, which the Nix
        # compiler wrapper then does not find ("ld: library not found for
        # -liconv"). And the deployment target is unset, so rustc falls back
        # to an older one than nixpkgs built its standard library for, and
        # the linker warns about every object file.
        + lib.optionalString pkgs.stdenv.hostPlatform.isDarwin ''

          [build]
          rustflags = ["-L", "native=${lib.getLib pkgs.libiconv}/lib"]

          [env]
          MACOSX_DEPLOYMENT_TARGET = "${pkgs.stdenv.hostPlatform.darwinMinVersion}"
        ''
      );

      # Runs what needs a database: every test, including the ones ignored
      # without one, and the check that the query cache in rust/.sqlx matches
      # the queries and the schema.
      #
      # The schema has one source, the Ecto migrations. The Elixir release
      # applies them to a new database, the same way as in production, so
      # there is no second copy of the schema to keep in step.
      #
      # The PostgreSQL server is the caller's: DATABASE_USER, DATABASE_PASS,
      # DATABASE_HOST and DATABASE_PORT name it, as for the app. The role must
      # be allowed to create a database and the extensions the migrations use
      # (cube, earthdistance). DATABASE_NAME is not used: every run creates
      # its own database and drops it again, so it starts from an empty one
      # and touches no existing one.
      #
      # Not a derivation: nixpkgs disables PostgreSQL inside Nix builds on
      # macOS (https://github.com/NixOS/nix/issues/12548), and the tests read
      # files outside rust/ (the Grafana dashboards and the characterization
      # goldens), so it runs on a checkout, from the project root.
      rust-database-tests = pkgs.writeShellApplication {
        name = "rust-database-tests";
        runtimeInputs = [
          pkgs.cargo
          pkgs.rustc
          pkgs.stdenv.cc
          pkgs.sqlx-cli
          pkgs.coreutils
        ];
        text = ''
          if [ ! -f rust/Cargo.toml ]; then
            echo "run this from the project root (no rust/Cargo.toml here)" >&2
            exit 1
          fi
          DATABASE_USER="''${DATABASE_USER:?must be set: DATABASE_* name the PostgreSQL server}"
          DATABASE_PASS="''${DATABASE_PASS:?must be set: DATABASE_* name the PostgreSQL server}"
          DATABASE_HOST="''${DATABASE_HOST:?must be set: DATABASE_* name the PostgreSQL server}"
          export DATABASE_PORT="''${DATABASE_PORT:-5432}"

          DATABASE_NAME="teslamate_rust_tests_$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
          export DATABASE_NAME

          # sqlx-cli takes the connection as a URL only. User and password
          # stay out of it, so they need no URL-encoding: sqlx reads them from
          # the libpq variables.
          with_database_url() {
            PGUSER="$DATABASE_USER" PGPASSWORD="$DATABASE_PASS" \
              DATABASE_URL="postgres://$DATABASE_HOST:$DATABASE_PORT/$DATABASE_NAME" "$@"
          }

          # Its own cargo home, so the configuration applies to every cargo
          # call, including the ones sqlx-cli makes, and the configuration in
          # the caller's cargo home does not.
          CARGO_HOME="$(mktemp -d)"
          export CARGO_HOME
          cp ${cargoConfig} "$CARGO_HOME/config.toml"

          database_created=false
          cleanup() {
            rm -rf "$CARGO_HOME"
            if [ "$database_created" = true ]; then
              with_database_url sqlx database drop -y
            fi
          }
          trap cleanup EXIT

          with_database_url sqlx database create
          database_created=true

          # The migrations need neither MQTT nor a cookie, but the release
          # reads its whole runtime configuration, which requires MQTT_HOST
          # unless MQTT is disabled, and its start script requires a cookie,
          # which the Nix package does not ship. The command starts no
          # distributed node, so nothing can connect with the cookie.
          DISABLE_MQTT=true RELEASE_COOKIE=unused \
            ${lib.getExe config.packages.default} eval "TeslaMate.Release.migrate"

          cd rust
          # The tests compile against the query cache, like the package build.
          # Every test, not only the ignored ones, which need the database:
          # the others run in the package build too, but leaving them out
          # here would save only their run time, not the compilation, and
          # one call would no longer be a complete test run.
          SQLX_OFFLINE=true cargo test --locked -- --include-ignored
          # All targets, so a query in a test is checked like one in src/.
          with_database_url cargo sqlx prepare --check -- --all-targets
        '';
      };
    in
    {
      options = {
        teslamate-rust = lib.mkOption {
          type = lib.types.package;
          readOnly = true;
        };
        teslamate-rust-clippy = lib.mkOption {
          type = lib.types.package;
          readOnly = true;
        };
      };

      config = {
        teslamate-rust = teslamate-rust;
        teslamate-rust-clippy = teslamate-rust-clippy;

        packages.teslamate-rust = teslamate-rust;
        packages.teslamate-rust-clippy = teslamate-rust-clippy;
        packages.rust-database-tests = rust-database-tests;
      };
    };
}

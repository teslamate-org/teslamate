{ inputs, ... }:
{
  imports = [
    inputs.devenv.flakeModule
  ];

  perSystem =
    {
      config,
      pkgs,
      lib,
      ...
    }:
    # legacy
    let
      inherit (lib) optional optionals;

      elixir = config.teslamate.elixir;

      nodejs = pkgs.nodejs;

      # Pinned to a major version, since the data directory in
      # .devenv/state/postgres only works with the major that initialized it;
      # the unversioned pkgs.postgresql alias moves with each nixpkgs release.
      # Same major as the elixir_test CI service.
      postgresql = pkgs.postgresql_19;

      postgres_port = 7000;
      mosquitto_port = 7001;
      process_compose_port = 7002;

      psql = pkgs.writeShellScriptBin "teslamate_psql" ''
        exec "${postgresql}/bin/psql" --host "$DATABASE_HOST" --user "$DATABASE_USER" --port "$DATABASE_PORT" "$DATABASE_NAME" "$@"
      '';
      mosquitto_sub = pkgs.writeShellScriptBin "teslamate_sub" ''
        exec "${pkgs.mosquitto}/bin/mosquitto_sub" -h "$MQTT_HOST" -p "$MQTT_PORT" -u "$MQTT_USERNAME" -P "$MQTT_PASSWORD" "$@"
      '';

      devenv = {
        containers = lib.mkForce { }; # https://github.com/cachix/devenv/issues/760
        devenv.root =
          let
            devenvRootFileContent = builtins.readFile inputs.devenv-root.outPath;
          in
          pkgs.lib.mkIf (devenvRootFileContent != "") devenvRootFileContent;
        packages =
          with pkgs;
          [
            elixir
            elixir-ls
            nodejs
            prefetch-npm-deps
            # for dashboard scripts
            jq
            psql
            mosquitto
            mosquitto_sub
            config.treefmt.build.wrapper
            pkgs.osv-scanner
            pkgs.typos # `typos`, same version as the `.#check-typos` CI check
            pkgs.reuse # `reuse lint`, same version as the `.#check-reuse` CI check
            pkgs.zizmor # `zizmor --offline .`, same version as the `.#check-github-actions-security` CI check
            pkgs.cargo
            pkgs.clippy
            pkgs.lldb # debugger for rust-lldb and the editors' lldb-dap
            pkgs.rust-analyzer
            pkgs.rustc # rust-analyzer needs rustc on PATH to find the sysroot
            pkgs.rustfmt
            # `cargo sqlx prepare` regenerates rust/.sqlx, the query cache the
            # sqlx macros check against without a database (as in CI);
            # `cargo sqlx prepare --check` verifies it.
            pkgs.sqlx-cli
          ]
          ++ builtins.attrValues config.treefmt.build.programs
          ++ optionals stdenv.hostPlatform.isLinux [
            inotify-tools
            glibcLocales
          ]
          ++ optional stdenv.hostPlatform.isDarwin terminal-notifier;
        enterShell = ''
          export PORT="4000"
          export ENCRYPTION_KEY="your_secure_encryption_key_here"
          export DATABASE_USER="teslamate"
          export DATABASE_PASS="your_secure_password_here"
          export DATABASE_NAME="teslamate"
          export DATABASE_HOST="127.0.0.1"
          export DATABASE_PORT="${toString postgres_port}"
          # For sqlx-cli. SQLX_OFFLINE keeps cargo builds on the query cache,
          # so they neither need a running database nor differ from CI;
          # `cargo sqlx prepare` overrides it.
          export DATABASE_URL="postgres://$DATABASE_USER:$DATABASE_PASS@$DATABASE_HOST:$DATABASE_PORT/$DATABASE_NAME"
          export SQLX_OFFLINE="true"
          export MQTT_HOST="127.0.0.1"
          export MQTT_PORT="${toString mosquitto_port}"
          export RELEASE_COOKIE="1234567890123456789"
          export TZDATA_DIR="$DEVENV_ROOT/elixir/tzdata"
          export MIX_REBAR3="${config.teslamate.rebar3}/bin/rebar3";
          # Show the output only if fetching fails, including stdout, where
          # Hex prints why the dependency resolution failed.
          if ! deps_output=$(MIX_EXS=elixir/mix.exs mix deps.get 2>&1); then
            printf '%s\n' "$deps_output" >&2
          fi
        '';
        # `devenv test` in the flake integration runs this script without
        # starting the processes: the database has to be up via `devenv up`.
        # wait_for_port is defined by devenv's own enterTest prelude.
        enterTest = ''
          wait_for_port ${toString postgres_port}
          (cd "$DEVENV_ROOT/elixir" && mix ci)
        '';
        processes.mqtt = {
          exec = "${pkgs.mosquitto}/bin/mosquitto -p ${toString mosquitto_port}";
        };
        process.managers.process-compose = {
          port = process_compose_port;
          # The TUI keeps `devenv up` in the foreground. To run the services
          # non-interactively, start them detached
          # with `devenv up --detached` and stop them via `devenv processes stop`.
          tui.enable = true;
        };
        services.postgres = {
          enable = true;
          package = postgresql;
          listen_addresses = "127.0.0.1";
          port = postgres_port;
          initialDatabases = [ { name = "teslamate"; } ];
          initialScript = ''
            CREATE USER teslamate with encrypted password 'your_secure_password_here';
            GRANT ALL PRIVILEGES ON DATABASE teslamate TO teslamate;
            ALTER USER teslamate WITH SUPERUSER;
          '';
        };
      };
    in
    {
      devenv.shells.default = devenv;
    };
}

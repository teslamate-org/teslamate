{ self }:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  teslamate = self.packages.${pkgs.stdenv.hostPlatform.system}.default;
  grafanaPostgresqlDatasource =
    self.packages.${pkgs.stdenv.hostPlatform.system}.grafana-postgresql-datasource;
  cfg = config.services.teslamate;
  # PostgreSQL runs on this host and the role matches the OS user teslamate:
  # connect via the local socket with peer authentication, without a password.
  useSocket = cfg.postgres.enable_server && cfg.postgres.user == "teslamate";
  # libpq connection string for the backup and maintenance scripts, each value
  # quoted for libpq. Over TCP, psql asks for the password itself.
  databaseConn = lib.concatStringsSep " " (
    lib.mapAttrsToList (key: value: "${key}='${lib.escape [ "\\" "'" ] (toString value)}'") {
      host = if useSocket then "/run/postgresql" else cfg.postgres.host;
      inherit (cfg.postgres) port user;
      dbname = cfg.postgres.database;
    }
  );
  # psql and pg_dump for the scripts. With the local server they come from its
  # own package, so client and server share the major version. NixOS defines
  # services.postgresql.package only while the server is enabled.
  postgresqlClient =
    if cfg.postgres.enable_server then
      config.services.postgresql.package
    else if cfg.postgres.package != null then
      cfg.postgres.package
    else
      pkgs.postgresql;

  # Anyone who reaches the Erlang distribution and knows RELEASE_COOKIE can run
  # code in TeslaMate. Only clients on this host use it (ExecStop and the
  # maintenance scripts), so the nodes and epmd, their name server, listen on
  # loopback. The node is named after localhost, as clients connect to the
  # address the name resolves to, and the hostname may resolve to another one.
  # Every client needs the same values: a client starts epmd if none is running.
  distributionEnvironment = {
    RELEASE_NODE = "teslamate@localhost";
    ERL_EPMD_ADDRESS = "127.0.0.1";
    ERL_AFLAGS = "-kernel inet_dist_use_interface {127,0,0,1}";
  };

  inherit (lib)
    mkEnableOption
    mkOption
    types
    mkIf
    mkMerge
    getExe
    literalExpression
    versionAtLeast
    ;
in
{
  options.services.teslamate = {
    enable = mkEnableOption "TeslaMate";

    secretsFile = mkOption {
      type = types.str;
      example = "/run/secrets/teslamate.env";
      description = lib.mdDoc ''
        Path to an env file containing the secrets used by TeslaMate.

        The file uses systemd `EnvironmentFile` syntax (`KEY="value"` lines,
        values may be wrapped in one pair of double quotes).

        Must contain at least:
        - `ENCRYPTION_KEY` - encryption key used to encrypt database
        - `DATABASE_PASS` - password used to authenticate to database
        - `RELEASE_COOKIE` - unique value used by elixir for clustering

        If the MQTT broker requires a password, it must also contain:
        - `MQTT_PASSWORD` - password of `services.teslamate.mqtt.user`
      '';
    };

    autoStart = mkOption {
      type = types.bool;
      default = true;
      description = "Whether to start teslamate on boot.";
    };

    listenAddress = mkOption {
      type = with types; nullOr str;
      default = null;
      example = "127.0.0.1";
      description = "IP address where the web interface is exposed or `null` for all addresses";
    };

    port = mkOption {
      type = types.port;
      default = 4000;
      description = "Port the TeslaMate service will listen on";
    };

    virtualHost = mkOption {
      type = types.str;
      default = if config.networking.domain == null then "localhost" else config.networking.fqdn;
      defaultText = literalExpression ''
        if config.networking.domain == null then "localhost" else config.networking.fqdn
      '';
      description = "Host part used for generating URLs throughout the app. Will be combined with urlPath";
    };

    urlPath = mkOption {
      type = types.str;
      default = "/";
      description = "Path prefix used for generating URLs throughout the app. Will be combined with virtualHost";
    };

    postgres = {
      enable_server = mkOption {
        type = types.bool;
        default = false;
        description = lib.mdDoc ''
          Whether to create a postgres server with the recommended configuration.

          Other settings will still be used even if `enable` is false to configure
          database connection.
        '';
      };

      package = mkOption {
        type = types.nullOr types.package;
        # The NixOS data directory depends on the PostgreSQL major version, so
        # a new default would start existing installations on an empty
        # cluster. Installations before 26.11 keep this module's fixed
        # default, 17; from 26.11 on, NixOS's own `system.stateVersion`
        # default of `services.postgresql.package` applies.
        default = if lib.versionOlder config.system.stateVersion "26.11" then pkgs.postgresql_17 else null;
        defaultText = literalExpression ''
          if lib.versionOlder config.system.stateVersion "26.11" then pkgs.postgresql_17 else null
        '';
        description = ''
          The postgresql package to use. `null` uses the NixOS default of
          `services.postgresql.package`, which depends on `system.stateVersion`.

          Without `enable_server`, it only provides `psql` and `pg_dump` for the
          backup and maintenance scripts: choose at least the major version of
          the database server. `null` then uses `pkgs.postgresql`.
        '';
      };

      user = mkOption {
        type = types.str;
        default = "teslamate";
        description = "PostgresQL database user";
      };

      database = mkOption {
        type = types.str;
        default = "teslamate";
        description = "PostgresQL database to connect to";
      };

      host = mkOption {
        type = types.str;
        default = "127.0.0.1";
        description = "Hostname of the database server";
      };

      port = mkOption {
        type = types.port;
        default = 5432;
        description = "Postgresql database port. Must be correct even if `services.teslamate.postgres.enable` is false";
      };
    };

    grafana = {
      enable = mkOption {
        type = types.bool;
        default = false;
        description = "Whether to create and provision grafana with the TeslaMate dashboards";
      };

      listenAddress = mkOption {
        type = types.str;
        default = "0.0.0.0";
        description = "IP address for grafana to listen to.";
      };

      port = mkOption {
        type = types.port;
        default = 3000;
        description = "Port for grafana web service";
      };

      urlPath = mkOption {
        type = types.str;
        default = "/";
        description = "Path that grafana is mounted on. Useful if using a reverse proxy to vend teslamate and grafana on the same port";
      };

      setDefaultDashboard = mkOption {
        type = types.bool;
        default = true;
        description = "Whether to set the TeslaMate home dashboard as the default dashboard in Grafana";
      };

      secretKeyFile = lib.mkOption {
        type = lib.types.path;
        description = "File with the Grafana secret_key for signing data source settings like secrets and passwords";
        default = /dev/null; # default as otherwise nix flake check fails as it is accessed with $__file
      };
    };

    mqtt = {
      enable = mkEnableOption "TeslaMate MQTT integration";

      host = mkOption {
        type = types.str;
        default = "127.0.0.1";
        description = "MQTT host";
      };

      port = mkOption {
        type = with types; nullOr port;
        default = null;
        example = 1883;
        description = "MQTT port. `null` uses 1883, or 8883 with `tls.enable`.";
      };

      user = mkOption {
        type = with types; nullOr str;
        default = null;
        example = "teslamate";
        description = ''
          MQTT username, or `null` to connect without one.

          Set the password as `MQTT_PASSWORD` in `services.teslamate.secretsFile`,
          so that it does not end up in the world-readable Nix store.
        '';
      };

      tls.enable = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Whether to connect to the MQTT broker over TLS. Without it, the
          username and password are sent unencrypted.

          TeslaMate verifies the certificate of the broker: it must be issued by
          a publicly trusted certificate authority and be valid for `host`.
        '';
      };

      discovery = {
        enable = mkEnableOption "Home Assistant MQTT discovery";

        url = mkOption {
          type = types.str;
          default = "";
          example = "https://teslamate.example.com/";
          description = "The TeslaMate URL surfaced in the discovered device panel.";
        };

        prefix = mkOption {
          type = types.str;
          default = "homeassistant";
          example = "homeassistant";
          description = "Discovery topic prefix. Must match Home Assistant's discovery_prefix setting.";
        };
      };
    };
  };

  config = mkIf cfg.enable (mkMerge [
    {
      users.users.teslamate = {
        isSystemUser = true;
        group = "teslamate";
        home = "/var/lib/teslamate";
        createHome = true;
      };
      users.groups.teslamate = { };

      systemd.services.teslamate = {
        description = "TeslaMate";
        after = [
          "network.target"
          "postgresql.service"
          # Database, role and password are provisioned here (no-op when using
          # an external database server, where the unit is absent).
          "postgresql-setup.service"
          "mosquitto.service"
        ];
        wantedBy = mkIf cfg.autoStart [ "multi-user.target" ];
        serviceConfig = {
          User = "teslamate";
          Restart = "on-failure";
          RestartSec = 5;

          WorkingDirectory = "/var/lib/teslamate";

          ExecStartPre = ''${getExe teslamate} eval "TeslaMate.Release.migrate"'';
          ExecStart = "${getExe teslamate} start";
          ExecStop = "${getExe teslamate} stop";

          EnvironmentFile = cfg.secretsFile;
        };
        environment = mkMerge [
          distributionEnvironment
          {
            PORT = toString cfg.port;
            DATABASE_USER = cfg.postgres.user;
            DATABASE_NAME = cfg.postgres.database;
            DATABASE_HOST = cfg.postgres.host;
            DATABASE_PORT = toString cfg.postgres.port;
            VIRTUAL_HOST = cfg.virtualHost;
            URL_PATH = cfg.urlPath;
            HTTP_BINDING_ADDRESS = mkIf (cfg.listenAddress != null) cfg.listenAddress;
            DISABLE_MQTT = mkIf (!cfg.mqtt.enable) "true";
          }
          # When PostgreSQL runs on the same host, connect via the local socket
          # using peer authentication instead of TCP with a password. This only
          # works for the default role name, since the socket branch in
          # runtime.exs authenticates as the systemd unit's OS user (teslamate).
          (mkIf useSocket {
            DATABASE_SOCKET_DIR = "/run/postgresql";
          })
          (mkIf cfg.mqtt.enable {
            MQTT_HOST = cfg.mqtt.host;
            MQTT_PORT = mkIf (cfg.mqtt.port != null) (toString cfg.mqtt.port);
            MQTT_USERNAME = mkIf (cfg.mqtt.user != null) cfg.mqtt.user;
            MQTT_TLS = mkIf cfg.mqtt.tls.enable "true";
            MQTT_HOME_ASSISTANT_DISCOVERY = mkIf cfg.mqtt.discovery.enable "true";
            MQTT_HOME_ASSISTANT_DISCOVERY_PREFIX = mkIf cfg.mqtt.discovery.enable cfg.mqtt.discovery.prefix;
            MQTT_HOME_ASSISTANT_DISCOVERY_URL = mkIf (
              cfg.mqtt.discovery.enable && cfg.mqtt.discovery.url != ""
            ) cfg.mqtt.discovery.url;
          })
        ];
      };

      # idiomatic backup and restore and maintenance scripts
      environment.systemPackages = with pkgs; [
        (callPackage ./backup_and_restore.nix { inherit databaseConn postgresqlClient; })
        (callPackage ./maintenance.nix {
          inherit databaseConn postgresqlClient distributionEnvironment;
          environmentFilePath = cfg.secretsFile;
          getExe = getExe;
          teslamate = teslamate;
        })
      ];
    }
    (mkIf cfg.postgres.enable_server {
      assertions = [
        {
          # Mirror TeslaMate's runtime requirement (see
          # elixir/lib/teslamate/database_check.ex): >= 16.7 for 16.x, >= 17.3 for
          # 17.x, >= 18.0 for 18.x, or >= 19. Newer majors only produce a runtime
          # warning there, so they are allowed here as well. This also covers the
          # psql \getenv used in postStart, which needs PostgreSQL >= 14.
          assertion =
            let
              v = config.services.postgresql.package.version;
            in
            lib.versionAtLeast v "19"
            || (lib.versionAtLeast v "18" && lib.versionOlder v "19")
            || (lib.versionAtLeast v "17.3" && lib.versionOlder v "18")
            || (lib.versionAtLeast v "16.7" && lib.versionOlder v "17");
          message = "services.postgresql.package (${config.services.postgresql.package.version}) is not supported by TeslaMate: required is PostgreSQL >= 16.7 (16.x), >= 17.3 (17.x), >= 18 (18.x), or >= 19 (see elixir/lib/teslamate/database_check.ex). Choose a supported version with services.teslamate.postgres.package or services.postgresql.package.";
        }
      ];

      services.postgresql = {
        enable = true;
        package = mkIf (cfg.postgres.package != null) cfg.postgres.package;

        settings = {
          inherit (cfg.postgres) port;
        };

        ensureDatabases = [ cfg.postgres.database ];
        ensureUsers = [
          {
            name = cfg.postgres.user;
            ensureDBOwnership = cfg.postgres.user == cfg.postgres.database;
            # TeslaMate's migrations create the cube and earthdistance
            # extensions (see elixir/priv/repo/migrations/20190925152807_create_geo_extensions.exs).
            # These are not trusted extensions, so CREATE EXTENSION requires a
            # database superuser.
            ensureClauses.superuser = true;
          }
        ];
      };

      # ensureUsers creates the role without a password. Apply it out-of-band
      # from DATABASE_PASS so the secret never lands in the world-readable Nix
      # store (ensureUsers cannot set passwords). It is still required for
      # Grafana and for the TCP fallback (remote DB or a non-default role name),
      # even though TeslaMate itself connects via the socket with peer auth.
      #
      # ensureDatabases/ensureUsers run inside postgresql-setup.service, so we
      # hook there (after the role exists) and scope the secret to that unit.
      systemd.services.postgresql-setup = {
        serviceConfig.EnvironmentFile = cfg.secretsFile;
        # Read the password from the environment with psql's \getenv (so it is
        # never placed on the command line or shell-expanded) and quote it with
        # :'password', which produces a correctly escaped SQL string literal.
        # This is safe for any password, including ones containing single
        # quotes. Requires PostgreSQL >= 14 for \getenv.
        #
        # Both commands must be fed through a single stdin stream, not two
        # separate -c options: psql only performs :'var' interpolation when
        # reading from stdin/a file, and a \getenv variable set in one -c is not
        # available for interpolation in a following -c (it is sent verbatim,
        # producing a `syntax error at or near ":"`).
        #
        # The interpolated ALTER USER contains the cleartext password, which
        # would land in the PostgreSQL server log if the operator enabled
        # statement logging (log_statement, log_min_duration_statement) or
        # error-statement logging. Turn all three off for this session first
        # (allowed since we connect as the postgres superuser) so the secret is
        # never written to the log regardless of the server configuration.
        postStart = ''
          # A read-only standby cannot execute ALTER USER; the password is
          # replicated from the primary anyway.
          if [ "$(psql -d postgres -tAc 'SELECT pg_is_in_recovery()')" = "t" ]; then
            echo "PostgreSQL is in recovery (standby); skipping role password setup."
            exit 0
          fi
          if [ -z "''${DATABASE_PASS:-}" ]; then
            echo "DATABASE_PASS must be set in ${cfg.secretsFile} (services.teslamate.secretsFile)" >&2
            exit 1
          fi
          printf '%s\n' \
            "SET log_statement = 'none';" \
            "SET log_min_duration_statement = -1;" \
            "SET log_min_error_statement = 'panic';" \
            '\getenv password DATABASE_PASS' \
            "ALTER USER \"${cfg.postgres.user}\" WITH ENCRYPTED PASSWORD :'password'" \
            | psql -v ON_ERROR_STOP=1 -d postgres
        '';
      };
    })
    (mkIf cfg.grafana.enable {
      warnings =
        lib.optional (cfg.grafana.secretKeyFile == /dev/null)
          "teslamate: grafana.secretKeyFile is not set. Using the insecure default secret_key. Set grafana.secretKeyFile to a file containing a secure random key.";
      services.grafana = {
        enable = true;
        settings = {
          server = {
            domain = cfg.virtualHost;
            http_port = cfg.grafana.port;
            http_addr = cfg.grafana.listenAddress;
            root_url = "http://%(domain)s${cfg.grafana.urlPath}";
            serve_from_sub_path = cfg.grafana.urlPath != "/";
          };
          security = {
            allow_embedding = true;
            disable_gravatar = true;
            secret_key =
              if cfg.grafana.secretKeyFile == /dev/null then
                "SW2YcwTIb9zpOOhoPsMm" # old default value, see https://github.com/grafana/grafana/blob/0920e8bcc69f555a34462d0d2029a882272a0184/conf/defaults.ini#L334
              else
                "$__file{${cfg.grafana.secretKeyFile}}";
          };
          users = {
            allow_sign_up = false;
            default_language = "detect";
          };
          "auth.anonymous".enabled = false;
          "auth.basic".enabled = false;
          analytics.reporting_enabled = false;
          # Grafana never installs or checks plugins on grafana.com at runtime.
          # The NixOS module of nixpkgs 26.11 disables both whenever
          # declarativePlugins is set, but this module runs on the nixpkgs of
          # its users and sets declarativePlugins only for Grafana 13.2 or
          # later, so it disables them itself.
          analytics.check_for_plugin_updates = false;
          plugins.preinstall_disabled = true;
          dashboards.default_home_dashboard_path = mkIf cfg.grafana.setDefaultDashboard "${
            pkgs.lib.sources.sourceFilesBySuffices ../grafana/dashboards/internal [ ".json" ]
          }/home.json";
          date_formats.use_browser_locale = true;
          unified_alerting.enabled = false;
        };
        # The dashboards query PostgreSQL through this plugin, which Grafana no
        # longer bundles since 13.2. An older Grafana uses its bundled one,
        # and declarativePlugins stays unset as before.
        declarativePlugins = mkIf (versionAtLeast config.services.grafana.package.version "13.2") [
          grafanaPostgresqlDatasource
        ];
        provision = {
          enable = true;
          datasources.settings.datasources = [
            # extracted from ../grafana/datasource.yml
            {
              name = "TeslaMate";
              type = "postgres";
              url = "${cfg.postgres.host}:${toString cfg.postgres.port}";
              user = cfg.postgres.user;
              access = "proxy";
              basicAuth = false;
              withCredentials = false;
              isDefault = true;
              secureJsonData.password = "\${DATABASE_PASS}";
              jsonData = {
                postgresVersion = 1500;
                sslmode = "disable";
                database = cfg.postgres.database;
              };
              version = 1;
              editable = true;
            }
          ];
          # Need to duplicate dashboards.yml since it contains absolute paths
          # which are incompatible with NixOS
          dashboards.settings = {
            apiVersion = 1;
            providers = [
              {
                name = "teslamate";
                orgId = 1;
                folder = "TeslaMate";
                folderUid = "Nr4ofiDZk";
                type = "file";
                disableDeletion = false;
                allowUiUpdates = true;
                updateIntervalSeconds = 86400;
                options.path = lib.sources.sourceByRegex ../grafana/dashboards [ "^[^\/]*\.json$" ];
              }
              {
                name = "teslamate_internal";
                orgId = 1;
                folder = "Internal";
                folderUid = "Nr5ofiDZk";
                type = "file";
                disableDeletion = false;
                allowUiUpdates = true;
                updateIntervalSeconds = 86400;
                options.path = lib.sources.sourceFilesBySuffices ../grafana/dashboards/internal [ ".json" ];
              }
              {
                name = "teslamate_reports";
                orgId = 1;
                folder = "Reports";
                folderUid = "Nr6ofiDZk";
                type = "file";
                disableDeletion = false;
                allowUiUpdates = true;
                updateIntervalSeconds = 86400;
                options.path = lib.sources.sourceFilesBySuffices ../grafana/dashboards/reports [ ".json" ];
              }
            ];
          };
        };
      };

      systemd.services.grafana = {
        serviceConfig.EnvironmentFile = cfg.secretsFile;
        environment = {
          DATABASE_USER = cfg.postgres.user;
          DATABASE_NAME = cfg.postgres.database;
          DATABASE_HOST = cfg.postgres.host;
          DATABASE_PORT = toString cfg.postgres.port;
          DATABASE_SSL_MODE = "disable";
        };
      };
    })
  ]);
}

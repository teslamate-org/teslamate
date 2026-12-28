{ self, inputs, ... }:
{
  perSystem =
    {
      self',
      pkgs,
      lib,
      config,
      ...
    }:
    let
      inherit (inputs) nixpkgs;
      secretsDir = "teslamate-test";
      # Read by systemd as EnvironmentFile, never by Nix.
      secretsFile = "/run/${secretsDir}/secrets.env";
      # Read by Grafana through its file provider and by the test script, never
      # by Nix.
      grafanaAdminPasswordFile = "/run/${secretsDir}/grafana-admin-password";
      moduleTest =
        (nixpkgs.lib.nixos.runTest {
          hostPkgs = pkgs;
          defaults.documentation.enable = false;
          imports = [
            {
              name = "teslamate";
              nodes.server =
                { pkgs, lib, ... }:
                let
                  consumers = [
                    "postgresql-setup.service"
                    "teslamate.service"
                    "grafana.service"
                  ];
                in
                {
                  imports = [ self.nixosModules.default ];
                  virtualisation.cores = 4;
                  virtualisation.memorySize = 2048;

                  services.teslamate = {
                    enable = true;
                    inherit secretsFile;
                    postgres.enable_server = true;
                    grafana.enable = true;
                  };

                  # The test script checks the TeslaMate data source through
                  # Grafana's HTTP API, which needs a login. The module turns
                  # basic auth off; it is on only in this test VM, with an admin
                  # password generated below.
                  services.grafana.settings = {
                    "auth.basic".enabled = lib.mkForce true;
                    security.admin_password = "$__file{${grafanaAdminPasswordFile}}";
                  };
                  environment.systemPackages = [ pkgs.curl ];

                  # Fresh random secrets on every boot, so no fixed credentials
                  # land in the world-readable Nix store.
                  systemd.services.teslamate-test-secrets = {
                    before = consumers;
                    requiredBy = consumers;
                    path = [ pkgs.openssl ];
                    serviceConfig = {
                      Type = "oneshot";
                      RemainAfterExit = true;
                      RuntimeDirectory = secretsDir;
                      UMask = "0077";
                    };
                    script = ''
                      # A plain assignment, so set -e stops on an openssl failure
                      # instead of writing an empty value.
                      for key in ENCRYPTION_KEY DATABASE_PASS RELEASE_COOKIE; do
                        value="$(openssl rand -hex 32)"
                        echo "$key=$value"
                      done > ${secretsFile}

                      # Grafana reads this file itself, unlike the
                      # EnvironmentFile above, which systemd reads as root.
                      password="$(openssl rand -hex 32)"
                      install -m 0400 -o grafana /dev/null ${grafanaAdminPasswordFile}
                      printf '%s' "$password" > ${grafanaAdminPasswordFile}
                    '';
                  };
                };

              testScript = ''
                import json


                def grafana_api(path: str, *curl_args: str) -> str:
                    return " ".join(
                        [
                            "curl --silent --show-error",
                            '--user "admin:$(cat ${grafanaAdminPasswordFile})"',
                            *curl_args,
                            f"http://127.0.0.1:3000{path}",
                        ]
                    )


                server.wait_for_open_port(4000)
                server.wait_for_open_port(3000)

                # The dashboards query PostgreSQL through the TeslaMate data
                # source. Its health check runs through the plugin, so it passes
                # only when Grafana loaded the plugin under the provisioned type
                # and the plugin reaches the database.
                datasource = json.loads(
                    server.wait_until_succeeds(
                        grafana_api("/api/datasources/name/TeslaMate", "--fail")
                    )
                )
                health_request = grafana_api(
                    f"/api/datasources/uid/{datasource['uid']}/health",
                    "--write-out '\\n%{http_code}'",
                )
                health: dict = {}


                # Grafana answers with 200 when the health check passes and with
                # 400 and the same JSON when it fails. Any other status means it
                # could not run the check (yet), so the request is repeated, and
                # the last response is reported if it never runs.
                def health_check_ran(last_try: bool) -> bool:
                    _, output = server.execute(health_request)
                    body, _, status = output.rpartition("\n")
                    if status in ("200", "400"):
                        health.update(json.loads(body))
                        return True
                    if last_try:
                        raise Exception(
                            f"Grafana did not run the health check, HTTP {status}: {body}"
                        )
                    return False


                retry(health_check_ran)
                assert health["status"] == "OK", health


                def listeners(process: str) -> set[tuple[str, str]]:
                    """Return the address and port of each TCP listener of a process."""
                    sockets = server.succeed(
                        "ss --no-header --listening --tcp --numeric --processes"
                    )
                    found: set[tuple[str, str]] = set()
                    for socket in sockets.splitlines():
                        _, _, _, local, _, *owner = socket.split()
                        if f'"{process}"' in " ".join(owner):
                            address, _, port = local.rpartition(":")
                            found.add((address, port))
                    return found


                def assert_loopback_only(found: set[tuple[str, str]]) -> None:
                    assert found, "no listener found"
                    assert {address for address, _ in found} <= {"127.0.0.1", "[::1]"}, found


                # Anyone who reaches the Erlang distribution and knows the cookie
                # can run code in TeslaMate.
                with subtest("Erlang distribution listens on loopback only"):
                    assert_loopback_only(listeners("epmd"))
                    # The web interface is TeslaMate's only other listener.
                    assert_loopback_only(
                        {
                            (address, port)
                            for address, port in listeners("beam.smp")
                            if port != "4000"
                        }
                    )

                # There is no drive in this database, so the script fails either
                # way. This error can only come from the running TeslaMate.
                with subtest("maintenance scripts reach the running TeslaMate"):
                    _, output = server.execute("teslamate-close-drive 1 2>&1")
                    assert "Ecto.NoResultsError" in output, output

                # The package passes the commit to the build. If it does not
                # arrive there, the version shows "unknown".
                with subtest("the version shows the commit"):
                    server.succeed(
                        "journalctl --unit=teslamate.service"
                        " | grep -E 'Version: .* [(][0-9a-f]{7}(-dirty)?[)]'"
                    )

                # ExecStop asks the running TeslaMate to stop. If it fails,
                # systemd kills the process and the result is not "success".
                with subtest("TeslaMate stops cleanly"):
                    server.succeed("systemctl stop teslamate.service")
                    result = server.succeed(
                        "systemctl show --property=Result --value teslamate.service"
                    ).strip()
                    assert result == "success", result

                # epmd stopped together with TeslaMate, so the script starts it.
                with subtest("maintenance scripts start epmd on loopback only"):
                    assert not listeners("epmd"), "epmd is still running"
                    server.fail("teslamate-close-drive 1")
                    assert_loopback_only(listeners("epmd"))
              '';
            }
          ];
        }).config.result;

      # Spell-checks the source with typos. Runs from the root of the flake
      # source, like `typos` on a checkout, so typos picks up .typos.toml there
      # and reports paths relative to the repository root. The flake source
      # holds only tracked files, so nothing gitignored is checked. typos exits
      # non-zero on any finding, which fails the build.
      spellCheck = pkgs.runCommand "spell-check" { nativeBuildInputs = [ pkgs.typos ]; } ''
        cd ${self}
        typos
        touch $out
      '';

      # Every file must declare copyright and license: REUSE.toml covers the
      # repository, LICENSES/ holds the license texts. The flake source holds
      # only tracked files, so nothing gitignored is checked.
      reuseCompliance = pkgs.runCommand "reuse-compliance" { nativeBuildInputs = [ pkgs.reuse ]; } ''
        reuse --root ${self} lint
        touch $out
      '';

      # Audits the GitHub Actions workflows, composite actions and Dependabot
      # config with zizmor. `--offline` skips the audits that need the GitHub
      # API, so the result depends only on the source and the zizmor version
      # pinned by flake.lock. zizmor exits non-zero on any finding of its
      # default persona, which fails the build.
      githubActionsSecurity =
        pkgs.runCommand "github-actions-security" { nativeBuildInputs = [ pkgs.zizmor ]; }
          ''
            zizmor --offline ${self}
            touch $out
          '';
    in
    {
      # Also a package, so CI can build it as `.#check-reuse` for the current
      # system instead of hardcoding one, like `.#check-treefmt-toml`.
      packages.check-typos = spellCheck;
      packages.check-reuse = reuseCompliance;
      packages.check-github-actions-security = githubActionsSecurity;

      checks = {
        typos = spellCheck;
        reuse = reuseCompliance;
        github-actions-security = githubActionsSecurity;
        teslamate-rust = config.teslamate-rust;
        teslamate-rust-clippy = config.teslamate-rust-clippy;
      }
      // (
        if pkgs.stdenv.hostPlatform.isLinux then
          {
            default = moduleTest;
          }
        else
          { }
      );
    };
}

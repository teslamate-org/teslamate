{
  config,
  lib,
  self,
  ...
}:
let
  pluginId = "grafana-postgresql-datasource";
  api = "https://grafana.com/api/plugins/${pluginId}";

  # Version of the plugin and the hash of its package for each system below,
  # written by `nix run .#update-grafana-postgresql-datasource`. JSON rather
  # than Nix, so that update-nix-hashes, which refreshes the hashes pinned in
  # nix/**/*.nix by building the TeslaMate package, leaves these alone.
  sourcesFile = "nix/${pluginId}.json";

  # grafana.com names a platform's package "<GOOS>-<GOARCH>", the key
  # grafanaPlugins.grafanaPlugin selects by. The sources cover the systems the
  # flake supports.
  platformKey = go: "${go.GOOS}-${go.GOARCH}";
  platformKeys = map (system: platformKey (lib.systems.elaborate system).go) config.systems;
in
{
  perSystem =
    { pkgs, ... }:
    let
      sources = lib.importJSON (self + "/${sourcesFile}");
      inherit (pkgs.stdenv.hostPlatform) go;
      key = platformKey go;
      # The Grafana of this flake's nixpkgs, the one the NixOS module test runs.
      grafanaVersion = pkgs.grafana.version;
    in
    {
      # Grafana no longer bundles its PostgreSQL data source since 13.2. The
      # NixOS module provides it through services.grafana.declarativePlugins
      # for Grafana 13.2 or later, so it is pinned and fetched at build time
      # like every other dependency. Built with the helper of this flake's
      # nixpkgs, as is the TeslaMate package, so its interface is the one the
      # NixOS module test runs against.
      packages.${pluginId} = pkgs.grafanaPlugins.grafanaPlugin {
        pname = pluginId;
        inherit (sources) version;
        # Only the host's package, with its URL built from the host platform.
        packages.${key} = {
          hash = sources.hashes.${key} or (throw "${sourcesFile} has no hash for ${key}");
          url = "${api}/versions/${sources.version}/download?os=${go.GOOS}&arch=${go.GOARCH}";
        };
        meta = {
          description = "PostgreSQL data source for Grafana, which the TeslaMate dashboards query";
          license = lib.licenses.agpl3Only;
        };
      };

      # Points the sources at the newest release on grafana.com that is
      # compatible with grafanaVersion. The hashes are the ones grafana.com
      # publishes for each package, so nothing is downloaded; the build checks
      # them when it fetches the package.
      packages."update-${pluginId}" = pkgs.writeShellApplication {
        name = "update-${pluginId}";
        runtimeInputs = [
          pkgs.curl
          pkgs.jq
          pkgs.nix
        ];
        text = ''
          # Anchored on the flake, like update-nix-hashes.
          if [ ! -f flake.nix ]; then
            echo "run this from the project root (no flake.nix here)" >&2
            exit 1
          fi

          # grafana.com marks each release with isCompatible for the Grafana
          # version in the grafana-version header, as Grafana's own plugin
          # installer asks it. The response states that the releases come
          # newest first, which is checked, so the first compatible release is
          # the newest one.
          releases="$(curl --fail --silent --show-error --header "grafana-version: ${grafanaVersion}" "${api}/versions")"
          release="$(jq --exit-status '
            if [.orderBy, .direction] != ["version", "desc"] then
              error("grafana.com no longer lists the releases newest first")
            else
              first(.items[] | select(.isCompatible))
                // error("no release is compatible with Grafana ${grafanaVersion}")
            end
          ' <<<"$releases")"
          version="$(jq --raw-output '.version' <<<"$release")"

          hashes='{}'
          for platform in ${lib.escapeShellArgs platformKeys}; do
            # --exit-status fails on a missing package or hash instead of
            # writing null, so a release without one of the platforms is not
            # pinned.
            sha256="$(jq --raw-output --exit-status --arg platform "$platform" '.packages[$platform].sha256' <<<"$release")"
            hash="$(nix --extra-experimental-features nix-command hash convert --hash-algo sha256 --to sri "$sha256")"
            hashes="$(jq --arg platform "$platform" --arg hash "$hash" '.[$platform] = $hash' <<<"$hashes")"
          done

          jq --null-input --arg version "$version" --argjson hashes "$hashes" \
            '{version: $version, hashes: $hashes}' > ${sourcesFile}
          echo "${pluginId}: $version"
        '';
      };
    };
}

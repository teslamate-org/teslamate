{ self, ... }:
{
  perSystem =
    {
      lib,
      pkgs,
      system,
      ...
    }:
    let
      # beam_minimal is Erlang without wx and systemd support. wx only draws
      # native desktop windows for Erlang tools such as observer, while
      # TeslaMate's interface is a web app served over HTTP; the systemd
      # support only adds socket activation for epmd, which TeslaMate does not
      # use. wx pulls a GUI stack (wxwidgets, webkitgtk) into every build:
      # 0.5 GiB of the NixOS module test's build closure. The devenv shell and
      # the lint app use this toolchain too, so development matches the release.
      #
      # Since nixpkgs 26.11, fetchMixDeps and mixRelease no longer take
      # `elixir` or `hex`: they use the package set's own. Overriding the
      # set's Elixir pins it for the mix deps, hex and the release alike, and
      # mix.exs needs a newer Elixir than the set's default.
      beamPackages = pkgs.beam_minimal.packages.erlang_29.overrideScope (
        final: prev: {
          elixir = final.elixir_1_20;
        }
      );
      elixir = beamPackages.elixir;
      rebar3 = beamPackages.rebar3;

      # The whole repository, under a fixed name: mix.exs reads ../VERSION and
      # the build needs ../grafana/dashboards, and sourceRoot below must not
      # depend on how Nix names the copied tree (a dirty checkout gets a
      # double-hashed store path, so the usual "source" would not match).
      srcName = "teslamate-src";
      src = builtins.path {
        path = ../..;
        name = srcName;
      };
      # Files needed during evaluation, here and in assetsRoot below, are read
      # from the source tree, not from src: `nix flake check --no-build` does
      # not write to the store, so src may not exist there.
      version = lib.trim (builtins.readFile ../../VERSION);
      # The commit shown next to the version, as TeslaMate.Version.Revision
      # expects it: the full hash, with -dirty for uncommitted changes. A flake
      # from a path: or tarball source has neither, and the version then shows
      # "unknown". The variable is then left out rather than set to null, which
      # Nix would pass as an empty string and so fail the build.
      revision = self.rev or self.dirtyRev or null;
      pname = "teslamate";

      mixFodDeps = beamPackages.fetchMixDeps {
        TOP_SRC = src;
        pname = "${pname}-mix-deps";
        inherit src version;
        # See src above for why the root is the repository, not elixir/.
        sourceRoot = "${srcName}/elixir";
        hash = "sha256-p3CQvFK/+c7WN1mN13SBbAgy+PmafcHhk+CTnKAM+iw="; # if you change the mix deps, you need to update this hash
        # hash = pkgs.lib.fakeHash;
      };

      nodejs = pkgs.nodejs;
      assetsRoot = ../../elixir/assets;

      # Every npm dependency is fetched from the integrity hashes in
      # assets/package-lock.json, which is why this needs no aggregate hash of
      # its own. phoenix, phoenix_html and phoenix_live_view are not npm
      # dependencies: the asset build in postBuild below resolves them from
      # ./deps, the link to the mix deps that mixRelease itself creates in its
      # configurePhase.
      nodePackages = pkgs.importNpmLock.buildNodeModules {
        npmRoot = assetsRoot;
        inherit nodejs;
        derivationArgs = {
          pname = "${pname}-assets";
          inherit version;
          postInstall = ''
            ln -s $out/node_modules/.bin $out/bin
          '';
        };
      };

      # Only the release gets the revision: mixFodDeps is a fixed-output
      # derivation and must not change with every commit.
      teslamate = beamPackages.mixRelease (
        {
          TOP_SRC = src;
          inherit
            pname
            version
            src
            mixFodDeps
            ;
          # See src above for why the root is the repository, not elixir/.
          sourceRoot = "${srcName}/elixir";

          postBuild = ''
            ln -sf ${nodePackages}/node_modules assets/node_modules
            export PATH="${pkgs.nodejs}/bin:${nodePackages}/bin:$PATH"
            ${nodejs}/bin/npm run deploy --prefix ./assets

            # for external task you need a workaround for the no deps check flag
            # https://github.com/phoenixframework/phoenix/issues/2690
            mix do deps.loadpaths --no-deps-check, phx.digest
            mix phx.digest --no-deps-check
          '';

          postInstall = ''
            install -Dm444 -t $out/share/doc/teslamate ${src}/NOTICE ${src}/LICENSE
          '';

          meta = {
            mainProgram = "teslamate";
            license = lib.licenses.agpl3Plus;
          };
        }
        // lib.optionalAttrs (revision != null) { env.TESLAMATE_REVISION = revision; }
      );
    in
    {
      options = {
        teslamate.elixir = lib.mkOption {
          type = lib.types.package;
          readOnly = true;
        };
        teslamate.rebar3 = lib.mkOption {
          type = lib.types.package;
          readOnly = true;
        };
      };

      config = {
        teslamate = {
          inherit elixir rebar3;
        };

        packages = {
          default = teslamate;
        };
      };
    };
}

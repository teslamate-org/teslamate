---
title: NixOS install
sidebar_label: NixOS
---

import HomeNetwork from "./\_home-network.md";
import SecureConnection from "./\_secure-connection.md";

This document provides the necessary steps for installation of TeslaMate on [NixOS](https://nixos.org/).

:::info

<HomeNetwork />

By default, TeslaMate and Grafana listen on all addresses, and the module opens no firewall ports: opening port 4000 or 3000 exposes them.

<SecureConnection />

Alternatively, you can use a reverse proxy (such as Traefik or [Caddy](https://nixos.wiki/wiki/Caddy)) with TLS and authentication to secure your TeslaMate instance before exposing it to the internet.
Behind a reverse proxy, set both `listenAddress` options to `"127.0.0.1"` as in the example below.

:::

## Requirements

- NixOS _(if you are new to NixOS, see [NixOS getting started](https://nixos.org/learn/))_
- A Machine that's always on, so TeslaMate can continually fetch data
- At least 1 GB of RAM on the machine for the installation to succeed. It is recommended to have at least 2 GB of RAM for optimal operation.
- External internet access, to talk to tesla.com

## Instructions

We provide a flake module that can be used to install TeslaMate on NixOS. To use it, you need to have Nix flakes enabled. If you don't have them enabled yet, follow the [NixOS documentation](https://nixos.wiki/wiki/Flakes).

The options for the module are documented in the [module.nix](https://github.com/teslamate-org/teslamate/blob/main/nix/module.nix).

In the `inputs` section of your flake add:

```nix
teslamate.url = "github:teslamate-org/teslamate/main";
```

If you would like to pin to a specific version, you can do so for example like this:

```nix
teslamate.url = "github:teslamate-org/teslamate?rev=c37638b320e0beea97c5d51fea51cd9fdbd07ce0"; # v2.0.0
```

To enable the TeslaMate service, your config could look like this (note: this will conflict with any existing PostgreSQL/Grafana servers, because NixOS modules do not support multiple instances).

```nix
{
  config,
  lib,
  inputs,
  ...
}:
{
imports = [ inputs.teslamate.nixosModules.default ];

config = services.teslamate = {
      enable = true;
      secretsFile = "/run/secrets/teslamate.env"; # you can use agenix for sure: config.age.secrets.teslamateEnv.path;
      # the secrets file must contain at least:
      #  - `ENCRYPTION_KEY` - encryption key used to encrypt database
      #  - `DATABASE_PASS` - password used to authenticate to database
      #  - `RELEASE_COOKIE` - unique value used by elixir for clustering
      # if the MQTT broker requires a password, it must also contain:
      #  - `MQTT_PASSWORD` - password of `mqtt.user`
      autoStart = true;
      listenAddress = "127.0.0.1";
      port = 4000;
      virtualHost = "$[your-domain]";
      urlPath = "/";

      postgres = {
        enable_server = true;
        user = "teslamate";
        database = "teslamate";
        host = "127.0.0.1";
        port = 5432;
      };

      grafana = {
        enable = true;
        listenAddress = "127.0.0.1";
        port = 3000;
        urlPath = "/";
      };

      mqtt = {
        enable = true;
        host = "127.0.0.1";
        port = 1883;

        # Optional: username, with `MQTT_PASSWORD` in the secrets file
        # user = "teslamate";

        # Optional: connect over TLS, recommended if the broker runs on another machine.
        # Set `host` to the name in the broker's certificate and `port` to its TLS port, usually 8883.
        # tls.enable = true;

        # Optional: Home Assistant MQTT discovery
        discovery = {
          enable = true;
          url = "https://teslamate.example.com/";
        };
      };
    };
}
```

With `grafana.enable` and Grafana 13.2 or later, the module installs Grafana's PostgreSQL data source plugin through `services.grafana.declarativePlugins`. Grafana then loads plugins only from that list, so add any further plugins you need to `services.grafana.declarativePlugins` in your configuration.

If you want to use the TeslaMate web interface via a reverse proxy, you can use the following snippet if you have already Caddy service running:

```nix
{
    services.caddy.virtualHosts."[your-sub-domain for TeslaMate]" = {
      useACMEHost = "[your-baseDomain]";
      extraConfig = ''
        reverse_proxy http://127.0.0.1:4000
      '';
    };

    services.caddy.virtualHosts."[your-sub-domain for grafana]" = {
      useACMEHost = "[your-baseDomain]";
      extraConfig = ''
        reverse_proxy http://127.0.0.1:3000
      '';
    };
}
```

## Usage

1. [Generate an access and refresh token](tokens.md)
2. Open the web interface [http://your-ip-address:4000](http://localhost:4000)
3. Enter the access and refresh token on the sign-in page
4. The Grafana dashboards are available at [http://your-ip-address:3000](http://localhost:3000). Log in with the default user `admin` (initial password `admin`) and enter a secure password.
5. In the TeslaMate web interface, go to _Settings → URLs_ and set the _Web App_ and _Dashboards_ URLs, so the links between TeslaMate and Grafana work in both directions.

## Update

To update the running TeslaMate configuration to the latest version, follow: [Upgrading to a new version](../upgrading.mdx)

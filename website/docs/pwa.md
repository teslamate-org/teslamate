---
title: Use as App — Progressive Web App (PWA)
---

## Use as App — Progressive Web App (PWA)

TeslaMate can be installed as a Progressive Web App (PWA) from your own self‑hosted instance. Installing your instance adds it to the home screen and opens it in its own window, without the browser's address bar and toolbars.

### Requirements

- The TeslaMate URL must be served over HTTPS.

:::info
HTTPS encrypts the connection but adds no login.
This setup is recommended only if you are running TeslaMate **on your home network**, as TeslaMate has no built-in authentication and Grafana's default login grants full access to the TeslaMate database, so the network is the trust boundary.
If you intend to access TeslaMate from the Internet, the recommended way is to use a secure connection (such as a VPN, Tailscale, ZeroTier, or a Cloudflare Tunnel with TLS and authentication) for secured access to your TeslaMate instance outside your home network.
Alternatively, you can use a reverse proxy (such as Traefik, Apache2 or Caddy) with TLS and authentication to secure your TeslaMate instance before exposing it to the internet, check out the [advanced guides with Traefik](advanced_guides/traefik.md) for an example how to use Traefik with TeslaMate. Or you can use the [advanced guides with Apache](advanced_guides/apache.md) to set up TeslaMate with Apache2, TLS and HTTP Basic Auth.
The [Docker](installation/docker.md) and [NixOS](installation/nixos.md) installation guides list which ports this concerns.
:::

### Install

- Android (Chrome / others): open your TeslaMate URL → browser menu (⋮) → "Add to Home screen" → follow prompts.
- iOS (only use Safari): open your TeslaMate URL → Share → "Add to Home Screen" → confirm.
- Desktop (Chrome / others): open your TeslaMate URL → click the install icon in the address bar or Menu → "Install App".
- For browser‑specific details consult your browser's documentation.

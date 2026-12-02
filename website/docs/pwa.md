---
title: Use as App — Progressive Web App (PWA)
---

import HomeNetwork from "./installation/\_home-network.md";
import SecureConnection from "./installation/\_secure-connection.md";
import ReverseProxyGuides from "./installation/\_reverse-proxy-guides.md";

TeslaMate can be installed as a Progressive Web App (PWA) from your own self‑hosted instance. Installing your instance adds it to the home screen and opens it in its own window, without the browser's address bar and toolbars.

## Requirements

- The TeslaMate URL must be served over HTTPS.

:::info

HTTPS encrypts the connection but adds no login.

<HomeNetwork />

<SecureConnection />

<ReverseProxyGuides />

The [Docker](installation/docker.md) and [NixOS](installation/nixos.md) installation guides list which ports this concerns.

:::

## Install

- Android (Chrome / others): open your TeslaMate URL → browser menu (⋮) → "Add to Home screen" → follow prompts.
- iOS (only use Safari): open your TeslaMate URL → Share → "Add to Home Screen" → confirm.
- Desktop (Chrome / others): open your TeslaMate URL → click the install icon in the address bar or Menu → "Install App".
- For browser‑specific details consult your browser's documentation.

---
title: Using the Tesla Fleet API and Telemetry Streaming (only for business fleet users)
---

## Official Tesla APIs

### Drawbacks for TeslaMate today

Using the Tesla Fleet API and Fleet Telemetry with TeslaMate today still has drawbacks that outweigh the benefits for individual users: usage-based costs, complex setup, and coarser location data in practice (setups reported in [#5558](https://github.com/teslamate-org/teslamate/discussions/5558) receive a location about every 10 seconds).
Although Fleet Telemetry exposes additional vehicle signals, TeslaMate cannot consume them yet; native Fleet Telemetry support is planned in [#5558](https://github.com/teslamate-org/teslamate/discussions/5558) and [#5921](https://github.com/teslamate-org/teslamate/issues/5921).

For now, the main reason to switch is if you are a Tesla Business Fleet user and the Owner API is no longer available to you.

### When Tesla Fleet API and Fleet Telemetry are needed

By default, TeslaMate uses the "_unofficial_" Owner API and streaming.

Tesla provides official APIs: the [Fleet API](https://developer.tesla.com/docs/fleet-api) and [Fleet Telemetry](https://developer.tesla.com/docs/fleet-api/fleet-telemetry), which replace the Owner API and legacy streaming respectively.

**Migration to the new API depends on your Tesla account type:**

1. **_[Tesla Business Fleet users](https://www.tesla.com/fleet):_** the Owner API has been [shut down for business accounts](https://developer.tesla.com/docs/fleet-api/announcements#2024-03-26-shutting-down-legacy-vehicle-api-endpoints). Fleet vehicles are migrated gradually, and an error message indicates that they must now use the official API.

2. **_Individual users:_** the Owner API is currently still accessible.

**Summary: if you are a Tesla Business Fleet user, you should migrate to the official API ASAP!** The official Tesla API will only become mandatory when the Owner API shuts down for all users. Until then, individual users can and should continue to use the Owner API for simpler setup, no API fees, and higher-resolution streaming in TeslaMate.

### Impacts/Limitations of New Endpoints

#### Tesla Fleet API: usage-based billing and limits

The [Fleet API](https://developer.tesla.com/docs/fleet-api) uses a usage-based (pay-per-use) pricing model across separate categories for data polling (`vehicle_data`), streaming signals, commands, and wakes, with a monthly discount included for developer accounts. See Tesla's [Fleet API pricing](https://developer.tesla.com/docs/fleet-api) and [billing and limits](https://developer.tesla.com/docs/fleet-api/billing-and-limits) documentation for current rates and limits.

Because TeslaMate currently continues to poll `vehicle_data` even while streaming, the included monthly discount can be exhausted quickly.
Without a payment method configured, accounts default to a zero spend limit after the monthly discount.
**Exceeding the billing limit suspends API access and removes the vehicle's Fleet Telemetry configuration, which Tesla does not restore automatically when access is re-enabled** (see [Excessive Bill Protection](https://developer.tesla.com/docs/fleet-api/billing-and-limits#excessive-bill-protection)).

#### Tesla Fleet Telemetry: not directly compatible with TeslaMate

[Tesla Fleet Telemetry](https://github.com/teslamotors/fleet-telemetry) differs from legacy Owner streaming. Vehicles open an mTLS WebSocket connection to your Fleet Telemetry server, which forwards records to a configurable [dispatcher](https://github.com/teslamotors/fleet-telemetry#personalized-backendsdispatchers) (such as Kafka, Google Pub/Sub, Kinesis, MQTT, ZMQ, Redis, or the stdout logger) rather than exposing the Owner streaming WebSocket format directly.

Fleet Telemetry evaluates signals in 500 ms buckets and emits a field only when both its configured `interval_seconds` (as low as 1 second for most fields) has elapsed and its value has changed (see [System Behavior](https://developer.tesla.com/docs/fleet-api/fleet-telemetry#system-behavior)).
Because signals are billed by volume and bridged into TeslaMate's legacy streaming format, setups in practice often trade off resolution for cost (for example, location updates roughly every 10 seconds as reported in [#5558](https://github.com/teslamate-org/teslamate/discussions/5558)).

#### How to Use Tesla APIs

The setup to use the official Tesla APIs ([described below](#tesla-fleet-api)) is complex.
You can use [third-party providers](#guide-for-third-party-providers) to access these APIs more easily.

## Guide for Third-Party Providers

Environment variables allow changing the API and streaming endpoints.
You must use the `URL` and the `TOKEN` given by the third party API provider.

### [MyTeslaMate](https://www.myteslamate.com) (free)

#### MyTeslaMate Fleet API

1. Log in the [MyTeslaMate](https://app.myteslamate.com) website **with your Tesla account** and go to the [MyTeslaMate Fleet](https://app.myteslamate.com/fleet) page to get your `TOKEN`.
1. Add the following environment variables (using your `TOKEN` instead of _`xxxx-xxxx-xxxx-xxxx`_):

```yml
# API Fleet
- TOKEN=xxxx-xxxx-xxxx-xxxx
- TESLA_API_HOST=https://api.myteslamate.com
- TESLA_AUTH_HOST=https://api.myteslamate.com
- TESLA_AUTH_PATH=/api/oauth2/v3
```

#### MyTeslaMate Streaming

MyTeslaMate also provides streaming by [reproducing the old streaming from the data sent by Fleet Telemetry](https://github.com/MyTeslaMate/websocket).

1. You need to "_Pair your vehicle(s)_" on the [fleet](https://app.myteslamate.com/fleet) page
1. Use the following dedicated environment variables:

   ```yml
   - TESLA_WSS_HOST=wss://streaming.myteslamate.com
   - TESLA_WSS_USE_VIN=true
   ```

1. Restart your instance

### [Teslemetry](https://teslemetry.com/pricing) (paid)

#### Teslemetry Fleet API

**_Important: Teslemetry uses per-vehicle subscription tiers with included streaming allowances and monthly command/polling credits (with optional credit top-ups). See [Teslemetry's pricing page](https://teslemetry.com/pricing) for current plans and limits._**

1. Log in to the [Teslemetry website](https://teslemetry.com) and create your `TOKEN`.
1. Use this `TOKEN` instead of _`xxxx-xxxx-xxxx-xxxx`_ and add the following environment variables:

   ```yml
   - TOKEN=xxxx-xxxx-xxxx-xxxx
   - TESLA_API_HOST=https://api.teslemetry.com
   - TESLA_AUTH_HOST=https://api.teslemetry.com
   - TESLA_AUTH_PATH=/api/oauth2/v3
   ```

1. Restart your instance

#### Teslemetry Streaming

**_Important: Teslemetry's streaming (SSE/webhooks) is incompatible with TeslaMate's legacy streaming setting; you MUST disable streaming manually in TeslaMate settings._**

## Guide to using the official Tesla API directly

### Requirements

- Advanced IT skills
- Dedicated public hosting (including hosting your application's public key at `/.well-known/appspecific/com.tesla.3p.public-key.pem`)
- A Tesla Developer account with a Fleet API application (usage-based billing with a monthly free discount; see [Billing and Limits](https://developer.tesla.com/docs/fleet-api/billing-and-limits))

### Tesla Fleet API

1. Set up a third-party application at [developer.tesla.com](https://developer.tesla.com) (or [developer.tesla.cn](https://developer.tesla.cn/docs/fleet-api) for China) as described in the [Tesla Fleet API getting started guide](https://developer.tesla.com/docs/fleet-api/getting-started/what-is-fleet-api).
1. Add the following environment variables:
   1. Use [the correct region](https://developer.tesla.com/docs/fleet-api/getting-started/regions-countries) in `TESLA_API_HOST`:
      - North America, Asia-Pacific (excluding China): [https://fleet-api.prd.na.vn.cloud.tesla.com](https://fleet-api.prd.na.vn.cloud.tesla.com)
      - Europe, Middle East, Africa: [https://fleet-api.prd.eu.vn.cloud.tesla.com](https://fleet-api.prd.eu.vn.cloud.tesla.com)
      - China: [https://fleet-api.prd.cn.vn.cloud.tesla.cn](https://fleet-api.prd.cn.vn.cloud.tesla.cn)
   1. Use the matching authentication host in `TESLA_AUTH_HOST`:
      - Global (North America, Asia-Pacific excluding China, Europe, Middle East, Africa): [https://fleet-auth.prd.vn.cloud.tesla.com](https://fleet-auth.prd.vn.cloud.tesla.com) (see [Third-Party Tokens](https://developer.tesla.com/docs/fleet-api/authentication/third-party-tokens))
      - China: [https://auth.tesla.cn](https://auth.tesla.cn) (see [developer.tesla.cn](https://developer.tesla.cn/docs/fleet-api))
   1. Update `TESLA_AUTH_CLIENT_ID` with the client ID of your Tesla application.

   ```yml
   # API Fleet (example for Europe, Middle East, Africa)
   - TESLA_API_HOST=https://fleet-api.prd.eu.vn.cloud.tesla.com
   - TESLA_AUTH_HOST=https://fleet-auth.prd.vn.cloud.tesla.com
   - TESLA_AUTH_PATH=/oauth2/v3
   - TESLA_AUTH_CLIENT_ID=xxxxxxxxx-xxxx-xxxx-xxxxxxxxxxxx
   ```

1. (Optional) If you want to send commands or use Fleet Telemetry:
   1. Pair your application's virtual key with the vehicle to use your own [Tesla Vehicle Command Protocol HTTP proxy](https://github.com/teslamotors/vehicle-command#using-the-http-proxy)
   2. Configure [Fleet Telemetry](https://developer.tesla.com/docs/fleet-api/fleet-telemetry) to [stream it to your TeslaMate](#streaming-via-tesla-telemetry)

#### Switching from Owners API to Fleet API

1. Sign out from the current Owners API by visiting the TeslaMate settings page
2. Follow steps 1 and 2 from [Tesla Fleet API](#tesla-fleet-api)
3. Restart your Docker instance for the change to take effect
4. With proper setup, your TeslaMate instance will sign in automatically with your client ID after restart

### Streaming via Tesla Telemetry

**_Important: if you don't set up your own streaming, you MUST disable streaming manually in TeslaMate settings._**

To set up your own streaming server using `MyTeslaMate/websocket` as a legacy WebSocket bridge, you can follow these steps:

1. Set up a [Tesla Fleet Telemetry](https://github.com/teslamotors/fleet-telemetry) instance on a public domain (e.g., _telemetry.mydomain.com_)
1. Add a [Google Pub/Sub dispatcher](https://github.com/teslamotors/fleet-telemetry#personalized-backendsdispatchers) to your own GCP Pub/Sub (required by the `MyTeslaMate/websocket` bridge below; `fleet-telemetry` itself supports several other dispatchers).
1. Set up a [MyTeslaMate Streaming Server from Fleet Telemetry Events](https://github.com/MyTeslaMate/websocket) on a public domain (e.g., _streaming.mydomain.com_)
1. Manually create a subscription to the `telemetry_V` topic created in Pub/Sub by Tesla Fleet Telemetry with:
   - Delivery type: Push
   - Endpoint URL: [https://streaming.mydomain.com](https://streaming.mydomain.com)
1. Update your environment variables:

   ```yml
   - TESLA_WSS_HOST=wss://streaming.mydomain.com
   - TESLA_WSS_USE_VIN=true
   ```

1. Restart your instance

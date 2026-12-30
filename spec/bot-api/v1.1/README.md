# `atum.bot-api/1.1` app-origin webhook amendment

- **Status:** frozen additive amendment, 2026-10-29.
- **Protocol release:** `@atum/protocol` 0.7.56.
- **Platform migration:** `0350_bot_api_webhook_app_origins.sql`.
- **Wire profile:** remains `atum.bot-api/1.1`.

## Contract

Every webhook delivery lease may carry `allowed_hosts`, a sorted, unique list of
lowercase exact DNS hostnames. The field is optional only for rolling deployment:
an older producer is parsed as `allowed_hosts: []`. Migration 0350 always emits
the field. No wildcard, scheme, port, path, user information, IP literal or app
slug is part of an allowed-host value.

The platform derives the list from the app catalog, not from request input. For
v1.1 it projects the exact hostname of the active, approved, conformant remote
`atum.app_versions.runtime_base_url`. The representation is an array so a later
additive catalog version can declare multiple reviewed app-owned origins without
changing the lease shape.

`atum.bot_api_webhook_set` accepts a non-empty URL only when its exact normalized
hostname is in the current app set. An unknown app slug with a valid catalog row
behaves exactly like any existing app. App names and slugs are never compiled
into the function.

## Consumer rule

The app-bot host retains all existing SSRF controls. For an endpoint at the
`atumplatform.com` apex or any subdomain, the hostname must also be an exact
member of `allowed_hosts`; otherwise delivery is refused before DNS or a socket.
The apex itself remains denied. Non-Atum external endpoints retain the previous
runtime behavior during rollout, while the platform refuses configuring a new
endpoint unless its host is the declared app origin.

## Deployment compatibility

Deploy the 0.7.56 Shell parser before applying migration 0350: it accepts an
older claim without the additive field. Then apply 0350, and only then rebuild
and deploy the app-bot image that consumes the field. This order avoids a strict
old Shell parser seeing a new SQL field and avoids a new app-bot image seeing an
empty rolling-compatibility set.

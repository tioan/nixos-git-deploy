# Changelog

## v0.4.0 – 2026-12-12

**Breaking:** timestamp metrics follow the [Prometheus naming conventions](https://prometheus.io/docs/practices/naming/) (`_timestamp_seconds` for Unix times). The values are unchanged.

| Before (v0.3.0) | Now |
|---|---|
| `<prefix>nixos_upgrade_last_success_seconds` | `<prefix>nixos_upgrade_last_success_timestamp_seconds` |
| `<prefix>deploy_hold_since_seconds{branch,commit}` | `<prefix>deploy_hold_since_timestamp_seconds{branch,commit}` |

- The `auto-upgrade` and `prebuild` VM tests run `promtool check metrics` over every file the upgrade, the hold and the prebuild write.
- The textfile-metrics input moves to v0.2.0 (`smart_selftest_last_power_on_hours` became `smart_selftest_last_power_on_seconds` there, see its changelog).

## v0.3.0 – 2026-12-09

Optional input groups for the prebuild (`services.gitDeploy.prebuild.optionalGroups`).

## v0.2.1 – 2026-12-01

The prebuild resets the checkout when the lock push fails.

## v0.2.0 – 2026-12-01

Nightly flake.lock prebuild (`services.gitDeploy.prebuild`).

## v0.1.0 – 2026-11-30

First release: signed pull deploys, deploy holds and try-confirm for NixOS.

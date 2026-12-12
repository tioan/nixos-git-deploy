# Changelog

## v0.3.2 – 2026-12-12

Test only (the same as v0.4.2 on main).

- Test `try-confirm`: wider confirmation windows. On a loaded build host the 1 min timer fired before the test confirmed, and the reboot took the VM away under the test driver.

## v0.3.1 – 2026-12-12

Fixes for NixOS 26.11, on the v0.3 line (metric names unchanged; v0.4.x renames them).

- `nixos-hold`: refresh the hold metric with `systemctl restart --no-block`. A `start` issued while the writer still ran from the previous refresh (`set`, then `merged` a moment later) was merged into that run, which could have read the hold file before it changed; the metric then stayed stale until the next timer run.
- Tests: import `ssh-keys.nix` as `pkgs.path + "/…"` instead of an interpolated string, which `nix flake check` could report as "path … is not valid" in a store without that copy.
- Test `try-confirm`: find the systemd-boot entry of the new generation by its `init=` path. 26.11's systemd-boot names entries `nixos-<contents hash>.conf`, no longer `…-specialisation-new.conf`.

## v0.3.0 – 2026-12-09

Optional input groups for the prebuild (`services.gitDeploy.prebuild.optionalGroups`).

## v0.2.1 – 2026-12-01

The prebuild resets the checkout when the lock push fails.

## v0.2.0 – 2026-12-01

Nightly flake.lock prebuild (`services.gitDeploy.prebuild`).

## v0.1.0 – 2026-11-30

First release: signed pull deploys, deploy holds and try-confirm for NixOS.

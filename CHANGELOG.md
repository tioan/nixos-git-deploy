# Changelog

## v0.3.7 – 2026-12-12

Test only (the same as v0.4.7 on main; [tioan/nixlab#1215](https://github.com/tioan/nixlab/issues/1215)).

- Test `upgrade-window`: arm the timer again when arming fired it at once. In the case without the fix that happens on half of all draws; the one-off slot was then spent and the test failed on an empty `NextElapseUSecRealtime` instead of arming again.

## v0.3.4 – 2026-12-12

The prebuild evaluates and builds once instead of once per host and check ([tioan/nixlab#326](https://github.com/tioan/nixlab/issues/326)).

- Every host's toplevel comes from one `nix eval` and one `nix build --keep-going`, so the hosts build side by side. A host that does not evaluate or build is still named (`failed to build: <host>`): when the one evaluation fails, the hosts are evaluated one by one.
- The checks before the push likewise. Only a check that failed is built once more, alone, by its derivation; before, every check was rebuilt one by one, each with its own evaluation (16 min on a night with 116 checks).
- New option `flakeCheck.maxJobs`: `--max-jobs` for the checks' build. With the daemon's 16 jobs, 53 NixOS VM tests ran up to 16 guests at once (44.5 GB memory peak, swap), and timing tests failed under that load.

## v0.3.3 – 2026-12-12

The fix of v0.4.2 on the v0.3 line: a deploy inside the nightly upgrade window no longer starts the upgrade in the middle of its own switch ([tioan/nixlab#1215](https://github.com/tioan/nixlab/issues/1215)).

- `nixos-upgrade.timer` uses a fixed random delay (`system.autoUpgrade.fixedRandomDelay = true`, derived from the machine ID). systemd drew a new delay whenever it armed the timer again, during a switch too; based on yesterday's run, "today's slot + the new delay" could already lie in the past, and the timer fired at once. Each host now runs at the same minute every night, between `dates` and 45 minutes after it.
- `nixos-upgrade` waits, before the hold check, while `nixos-rebuild-switch-to-configuration.service` runs (new option `switchWaitSec`, default 30 minutes, then the run is skipped). Its own switch failed on that transient unit before, and the running switch reported the failed upgrade as status 4.
- New VM test `upgrade-window`.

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

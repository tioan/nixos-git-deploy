# Changelog

## v0.5.2 – 2026-12-23

A failing optional group no longer holds the lock back once its last outputs were garbage-collected.

- The links in `groups/<name>/` are GC roots now. They were created in a temporary directory and moved, and a moved link is no GC root: the next garbage collection could delete the outputs.
- The upload leaves out a group's output that is gone from the store, names it in the log and removes its link. Before, `uploadCommand` got the dead link, and an upload that failed on it held back the lock for every host.

## v0.5.1 – 2026-12-20

The prebuild no longer holds the lock back on a check that needs its own store paths to evaluate.

- The prebuild instantiates all checks before `nix flake check --no-build`, which writes nothing to the store. A check that needs the closure of a `.drv` file or a copied source failed there on every lock whose paths were new.
- Test `auto-upgrade`: stop the rollback's timer and service one by one. With systemd 262 a timer already gone kept the service running, and the test timed out.

## v0.5.0 – 2026-12-20

A lock-only signer may only move the inputs named for it.

- **Breaking:** `verifySignatures.lockOnlySigners` needs the new `verifySignatures.lockOnlyInputs` (also `lockOnlyInputs` of `lib.mkAutoUpgradeGitPull`); without it the evaluation fails. List every input the build host updates, those of its optional groups included, on the build host and on each host that pulls.
- A lock-only commit is now compared with its parent's `flake.lock`. In the nodes of the listed inputs only `rev`, `narHash`, `lastModified` and `revCount` may change; other nodes, the set of nodes and the edges between them must stay. The refusal names the node and the field. Before, any change within `flake.lock` passed, a repointed input included.
- Not covered: which revision is pinned. Any commit the listed repository can serve passes.

## v0.4.9 – 2026-12-17

Test only.

- Test `upgrade-window`: retry when the timer elapses on its own just before the test's switch, and reset the timer's failed state so that arming it again does not hit its start limit. Both made the check flaky.

## v0.4.8 – 2026-12-15

While a `try-confirm` is unconfirmed, nothing switches the host.

- `nixos-git-deploy switch`, `try` and `hold-check` refuse while `nixos-confirm-rollback.timer` is active on the target, naming when it fires, or while the rollback itself runs. Before, only `try-confirm` checked: a plain deploy replaced the generation under test, and the armed rollback fired all the same.
- The nightly `nixos-upgrade` skips its run then (skipped, not failed).
- Not covered: a try armed while a deploy or upgrade is already running, and `nixos-rebuild` by hand.

## v0.4.7 – 2026-12-12

Test only (the same as v0.3.7 on the v0.3 line; [tioan/nixlab#1215](https://github.com/tioan/nixlab/issues/1215)).

- Test `upgrade-window`: arm the timer again when arming fired it at once. In the case without the fix that happens on half of all draws; the one-off slot was then spent and the test failed on an empty `NextElapseUSecRealtime` instead of arming again.

## v0.4.4 – 2026-12-12

The prebuild evaluates and builds once instead of once per host and check (the same as v0.3.4 on the v0.3 line; [tioan/nixlab#326](https://github.com/tioan/nixlab/issues/326)).

- Every host's toplevel comes from one `nix eval` and one `nix build --keep-going`, so the hosts build side by side. A host that does not evaluate or build is still named (`failed to build: <host>`): when the one evaluation fails, the hosts are evaluated one by one.
- The checks before the push likewise. Only a check that failed is built once more, alone, by its derivation; before, every check was rebuilt one by one, each with its own evaluation (16 min on a night with 116 checks).
- New option `flakeCheck.maxJobs`: `--max-jobs` for the checks' build. With the daemon's 16 jobs, 53 NixOS VM tests ran up to 16 guests at once (44.5 GB memory peak, swap), and timing tests failed under that load.

## v0.4.3 – 2026-12-12

Test only (the same as v0.3.2 on the v0.3 line).

- Test `try-confirm`: wider confirmation windows. On a loaded build host the 1 min timer fired before the test confirmed, and the reboot took the VM away under the test driver.

## v0.4.2 – 2026-12-12

A deploy inside the nightly upgrade window no longer starts the upgrade in the middle of its own switch ([tioan/nixlab#1215](https://github.com/tioan/nixlab/issues/1215)).

- `nixos-upgrade.timer` uses a fixed random delay (`system.autoUpgrade.fixedRandomDelay = true`, derived from the machine ID). systemd drew a new delay whenever it armed the timer again, during a switch too; based on yesterday's run, "today's slot + the new delay" could already lie in the past, and the timer fired at once. Each host now runs at the same minute every night, between `dates` and 45 minutes after it.
- `nixos-upgrade` waits, before the hold check, while `nixos-rebuild-switch-to-configuration.service` runs (new option `switchWaitSec`, default 30 minutes, then the run is skipped). Its own switch failed on that transient unit before, and the running switch reported the failed upgrade as status 4.
- New VM test `upgrade-window`.

## v0.4.1 – 2026-12-12

Fixes for NixOS 26.11 (the same as v0.3.1 on the v0.3 line).

- `nixos-hold`: refresh the hold metric with `systemctl restart --no-block`. A `start` issued while the writer still ran from the previous refresh (`set`, then `merged` a moment later) was merged into that run, which could have read the hold file before it changed; the metric then stayed stale until the next timer run.
- Tests: import `ssh-keys.nix` as `pkgs.path + "/…"` instead of an interpolated string, which `nix flake check` could report as "path … is not valid" in a store without that copy.
- Test `try-confirm`: find the systemd-boot entry of the new generation by its `init=` path. 26.11's systemd-boot names entries `nixos-<contents hash>.conf`, no longer `…-specialisation-new.conf`.

## v0.3.1 – 2026-12-12

The fixes of v0.4.1, on the v0.3 line (metric names as in v0.3.0).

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

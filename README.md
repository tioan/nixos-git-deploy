# nixos-git-deploy

Pull-based deploys for NixOS hosts that keep their configuration as a git checkout of a flake, with three safety nets:

- **Signature-checked nightly upgrades.** Each host fast-forwards its checkout and runs `nixos-rebuild switch` at night, but only to a commit that is SSH-signed by a key you trust. A second, weaker class of signer – a build host that updates `flake.lock` – is accepted only for commits that change `flake.lock` and nothing else, on top of a trusted commit. An unsigned tip, an unknown key or a lock-only signer that touches anything else fails the run before anything is built, and the host stays where it is.
- **Deploy holds.** `nixos-git-deploy try` switches a host to a topic branch and holds it there: the nightly upgrade skips the host until the branch is merged, then lifts the hold by itself.
- **Tries with a dead-man switch.** `nixos-git-deploy try-confirm` arms a rollback timer on the host *before* it activates anything, activates the branch with `switch-to-configuration test` in a detached unit, and keeps it only when you confirm from your workstation that the host is still reachable. No answer, no connection, or `n`, and the host switches – or reboots – back to the generation it ran before. A watchdog takes the same way back early when the host loses its network.

Tested with nixpkgs 26.05 on x86_64-linux (hosts) and aarch64-darwin (workstation).

| Output | What it is |
|---|---|
| `nixosModules.default` | All three modules below, with [nixos-textfile-metrics](https://github.com/tioan/nixos-textfile-metrics) for their metrics |
| `nixosModules.auto-upgrade` | `services.gitDeploy.autoUpgrade`: the nightly pull, signature check and switch |
| `nixosModules.hold` | `services.gitDeploy.hold`: `nixos-hold`, a metric and a login warning |
| `nixosModules.try-confirm-watchdog` | `services.gitDeploy.tryConfirm.watchdog`: the early way back of `try-confirm` |
| `packages.<system>.nixos-git-deploy` | The workstation side: `try`, `try-confirm`, `switch`, `hold-check`, `release`, `status` |
| `packages.<system>.nixos-hold` | The host side of holds, for hosts without the module |
| `lib.mkAutoUpgradeGitPull` | The verifying pull for given signers, e.g. to check a tip on the workstation before pushing |

## How it compares

- `system.autoUpgrade` in nixpkgs pulls and switches, but checks no signatures and knows no holds; the module here is built on it.
- [comin](https://github.com/nlewo/comin) is a pull-based GitOps daemon that can check SSH or GPG signatures of the tip, and tests changes on per-host `testing-<host>` branches. It has no lock-only signer class and is not packaged in nixpkgs.
- [deploy-rs](https://github.com/serokell/deploy-rs) is push-based; its magic rollback confirms automatically once it reconnects. `try-confirm` asks a human instead, can roll back by rebooting (checking first that a reboot lands in the old generation), waits for an activation that is still running before it rolls back, and has the network watchdog.

## Usage

```nix
{
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
  inputs.git-deploy.url = "github:tioan/nixos-git-deploy/v0.1.0";
  inputs.git-deploy.inputs.nixpkgs.follows = "nixpkgs";

  outputs =
    { nixpkgs, git-deploy, ... }:
    {
      nixosConfigurations.web1 = nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        modules = [
          git-deploy.nixosModules.default
          ./hosts/web1.nix
        ];
      };
    };
}
```

On the host, `/etc/nixos` is a clone of the repository with `main` as its upstream:

```nix
{ config, ... }:
{
  services.textfileMetrics.enable = true; # optional: the metrics below

  services.gitDeploy.autoUpgrade = {
    enable = true;
    flakeDir = /etc/nixos;
    pull = true;
    # Build exactly the lock that was signed - never update inputs here.
    updateInputs = [ ];
    deployKeyFile = "/run/secrets/git_deploy_key"; # read-only deploy key
    verifySignatures = {
      enable = true;
      trustedSigners.alice = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI... alice@laptop";
      # Optional: a build host that commits the updated flake.lock.
      lockOnlySigners.builder = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI... builder";
    };
    rebootWindow = {
      lower = "04:00";
      upper = "06:00";
    };
  };

  services.gitDeploy.hold.enable = true;

  services.gitDeploy.tryConfirm.watchdog = {
    enable = true;
    targets = [ "peer-a.example.org" ]; # plus the default gateways
  };
}
```

Pinning the host key of your git forge (`programs.ssh.knownHosts`) is up to you: the upgrade connects with `StrictHostKeyChecking=yes`.

Merges made with a forge's web button are signed with the forge's key, not yours, and are refused – merge locally with a signed merge commit (`git merge -S`) and push.

From the workstation, in the topic branch's checkout (clean, based on `origin/main`):

```console
$ nix run github:tioan/nixos-git-deploy -- try .#web1 root@web1.example.org --build-host root@builder.example.org
$ nix run github:tioan/nixos-git-deploy -- try-confirm .#web1 root@web1.example.org --minutes 10 --rollback reboot
$ nix run github:tioan/nixos-git-deploy -- status root@web1.example.org root@web2.example.org
$ nix run github:tioan/nixos-git-deploy -- release root@web1.example.org
```

After the branch is merged and the host has pulled it, its next upgrade lifts the hold. A hold made from a branch that was rebased or squashed on merge never becomes "merged" – drop it with `release`.

## Options

### `services.gitDeploy.autoUpgrade`

| Option | Default | Description |
|---|---|---|
| `enable` | `false` | The nightly upgrade (`system.autoUpgrade`, unit `nixos-upgrade`). |
| `flakeDir` | `/etc/nixos` | The flake's git checkout. |
| `flakeAttr` | host name | `nixosConfigurations` attribute to build. |
| `updateInputs` | `[ "nixpkgs" ]` | Inputs to update before the rebuild (`nix flake update`); must be `[ ]` with `verifySignatures`. |
| `pull` | `false` | Fast-forward the checkout to its upstream first. |
| `verifySignatures.enable` | `false` | Pull only to commits signed per the rules above. Needs `pull`. |
| `verifySignatures.trustedSigners` | `{ }` | Name → SSH public key; a commit signed by one is accepted with its history. |
| `verifySignatures.lockOnlySigners` | `{ }` | Name → SSH public key; accepted only for single-parent commits that change `flake.lock` alone. |
| `verifySignatures.package` | (read-only) | The verifying pull for these signers (`auto-upgrade-git-pull <dir>` or `--verify <rev>`), for other units that pull the same checkout. |
| `dates` | `"04:00"` | When to run (systemd calendar). |
| `allowReboot` | `true` | Reboot after a kernel or initrd change. |
| `rebootWindow` | `null` | `{ lower; upper; }`, HH:MM. |
| `rebootDueCommand` | `null` | Asked after a successful switch without a new kernel; exit 0 reboots anyway. |
| `deployKeyFile` | `null` | SSH key for the repository; null uses ssh's own configuration. |
| `gitAuthorEmail` | `<host>@<domain>` | Git identity of the unit. |

Also: a failed run puts `flake.lock` back, and so does the start of the next run; with `services.gitDeploy.hold` enabled a held host skips the run (the unit ends as skipped, not failed). The time of the last successful run is written as `<prefix>nixos_upgrade_last_success_seconds` to the textfile collector's directory, `<prefix>` being `services.textfileMetrics.metricPrefix`. An alert on it catches upgrades that have stopped for any reason, a refused tip included:

```yaml
- alert: NixosUpgradeStale
  expr: time() - nixos_upgrade_last_success_seconds > 3 * 86400
```

### `services.gitDeploy.hold`

| Option | Default | Description |
|---|---|---|
| `enable` | `false` | `nixos-hold`, the metric and the login warning. |
| `file` | `"/etc/nixos-hold"` | The hold file; its presence is the hold. |
| `commands.try` | `"nixos-git-deploy try"` | How holds are made, as named in the metric's help text. |
| `commands.release` | `"nixos-git-deploy release $(hostname)"` | How to drop a hold, as the login warning after 48 h suggests. |
| `package` | (read-only) | `nixos-hold` for `file`. |

`nixos-hold [status | get | set <branch> <commit> <by> | clear | merged <repo>]` – `merged` exits 0 when nothing holds the host back from `<repo>`'s HEAD, lifting a hold whose commit is in that history. The metric `<prefix>deploy_hold_since_seconds{branch,commit}` has one sample while a hold exists.

### `services.gitDeploy.tryConfirm.watchdog`

| Option | Default | Description |
|---|---|---|
| `enable` | `false` | Put `nixos-confirm-watchdog` into the system. Nothing runs it except the arm script of `try-confirm`, which starts the *old* generation's watchdog next to the rollback timer. |
| `targets` | `[ ]` | Names or addresses to ping; names are resolved when the try is armed. Targets that do not answer then are left out. |
| `defaultGateways` | `true` | Also ping the next hops of the default routes (v4 and v6, link-local included). |
| `checkInterval` | `10` | Seconds between rounds. |
| `pingTimeout` | `2` | Seconds per ping. |
| `cutOffAfter` | `180` | Seconds without any answer before the way back starts. |

## How `try-confirm` works

1. Checks: on a topic branch, clean tree, based on `--base` (default `origin/main`); no other branch holds the host; no earlier try waits for its answer.
2. Builds the system (`nixos-rebuild build`, optionally on `--build-host`).
3. On the host ([cli/try-confirm-arm.sh](cli/try-confirm-arm.sh)): arms `nixos-confirm-rollback.timer` and checks that it is active; in reboot mode first checks that the boot loader's default entry is the running generation (systemd-boot/lanzaboote via `bootctl`, or GRUB). Starts the old generation's watchdog where it has one. Then activates the new system with `switch-to-configuration test` in a unit of its own, holding a root login session so root's user manager survives the closing SSH session.
4. Waits until the activation has finished and the host answers under its own name, then asks `Keep it? [y/N]` – only on a terminal; piped input is refused.
5. On `y` ([cli/try-confirm-keep.sh](cli/try-confirm-keep.sh)): stops the watchdog and the timer, refuses if the rollback already started, sets the system profile and boot entry, and writes the hold. Anything else: the way back.

The rollback waits for an activation that is still running instead of switching back in the middle of it.

## Tests

`nix flake check` runs, on every system, the signature rules against a throwaway repository with keys generated at build time (`auto-upgrade-git-pull`), `nixos-hold` against a hold file (`nixos-hold`) and the CLI's build with shellcheck; on x86_64-linux also two NixOS VM tests:

- `auto-upgrade`: a local origin signed with nixpkgs' snakeoil keys; unsigned and unknown tips are refused before the rebuild, signed and lock-only commits are pulled, a leftover or broken `flake.lock` is put back, a hold skips the run, a merged hold is lifted.
- `try-confirm`: unconfirmed tries roll back, confirmed ones stay; the user-manager case; reboot mode on systemd-boot and GRUB, including the refusals; the watchdog firing on a cut-off host and staying quiet on a short outage.

## Credits

The pattern of `try-confirm` – apply, check from outside, keep only on confirmation within a deadline, otherwise revert – is BBBSnowball's [firewall-update](https://github.com/BBBSnowball/nixcfg/blob/35264a74189686e8ce0231b4752f85225d0c9e00/hosts/sonline0/firewall-update.sh) for iptables, here for a whole NixOS generation. No code was taken from it.

## License

MIT

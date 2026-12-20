# The nightly upgrade (modules/auto-upgrade.nix) with deploy holds
# (modules/hold.nix) in a throwaway VM: a local origin, signed with
# nixpkgs' snakeoil keys, and nixos-upgrade's rebuild replaced by a stand-in
# that records which commit it would have built. Checks that
#   - an unsigned tip fails the run before the rebuild, the checkout stays;
#   - a signed tip and a lock-only commit on top of it are pulled and built,
#     and the success metric is written;
#   - a flake.lock left modified is put back before the pull;
#   - a failed rebuild puts flake.lock back (ExecStopPost);
#   - a hold skips the run (not failed), a merged hold is lifted and the run
#     goes ahead; the hold metric follows the hold;
#   - an armed try-confirm rollback, or one running, skips the run (not
#     failed);
#   - promtool check metrics accepts the success and the hold metric.
{ pkgs, textfileMetrics }:
let
  keys = import (pkgs.path + "/nixos/tests/ssh-keys.nix") pkgs;
  flakeDir = "/var/lib/flake";
  textfiles = "/var/lib/prometheus-node-exporter-text-files";
in
pkgs.testers.runNixOSTest {
  name = "auto-upgrade";

  nodes.machine =
    { lib, pkgs, ... }:
    {
      imports = [
        textfileMetrics
        ../modules/default.nix
      ];

      services.textfileMetrics = {
        enable = true;
        metricPrefix = "test_";
      };

      services.gitDeploy.hold.enable = true;
      services.gitDeploy.autoUpgrade = {
        enable = true;
        flakeDir = /var/lib/flake;
        flakeAttr = "machine";
        updateInputs = [ ];
        pull = true;
        allowReboot = false;
        verifySignatures = {
          enable = true;
          trustedSigners.alice = keys.snakeOilEd25519PublicKey;
          lockOnlySigners.builder = keys.snakeOilPublicKey;
          lockOnlyInputs = [ "nixpkgs" ];
        };
      };

      # Only started by the test script.
      systemd.timers.nixos-upgrade.wantedBy = lib.mkForce [ ];
      # The stand-in for the rebuild: no flake to build here. It records the
      # commit it would have built; with /run/fail-rebuild it modifies
      # flake.lock first and fails, as an update followed by a broken build
      # would.
      systemd.services.nixos-upgrade.script = lib.mkForce ''
        cd ${flakeDir}
        if [ -e /run/fail-rebuild ]; then
          echo broken >> flake.lock
          exit 1
        fi
        git rev-parse HEAD > /run/rebuilt
      '';

      environment.systemPackages = [
        pkgs.openssh
        pkgs.prometheus.cli
      ];
      # For the test script's commits, in /etc/gitconfig.
      programs.git = {
        enable = true;
        config = {
          user.name = "test";
          user.email = "test@example.org";
          init.defaultBranch = "main";
          gpg.format = "ssh";
        };
      };
    };

  testScript = ''
    import itertools
    import json
    import shlex

    flake = "${flakeDir}"
    textfiles = "${textfiles}"

    machine.wait_for_unit("multi-user.target")
    machine.succeed(
        "install -m 0600 ${keys.snakeOilEd25519PrivateKey} /root/alice",
        "install -m 0600 ${keys.snakeOilPrivateKey} /root/builder",
        # ssh-keygen -Y sign needs the public half next to a PEM key.
        "echo '${keys.snakeOilEd25519PublicKey}' > /root/alice.pub",
        "echo '${keys.snakeOilPublicKey}' > /root/builder.pub",
        "ssh-keygen -q -t ed25519 -N ''' -f /root/stranger",
        "git init -q --bare /srv/origin.git",
        "git clone -q /srv/origin.git /root/work",
    )

    pins = itertools.count(1)

    def write_lock(owner="NixOS"):
        """A flake.lock with a new pin for nixpkgs, as a nightly update writes it."""
        n = next(pins)
        source = {"type": "github", "owner": "NixOS", "repo": "nixpkgs"}
        locked = {**source, "owner": owner, "rev": f"{n:040x}", "lastModified": n}
        lock = {
            "nodes": {
                "nixpkgs": {"locked": locked, "original": source},
                "root": {"inputs": {"nixpkgs": "nixpkgs"}},
            },
            "root": "root",
            "version": 7,
        }
        return f"echo {shlex.quote(json.dumps(lock))} > /root/work/flake.lock"

    def commit(key, *files, owner="NixOS"):
        """Change the files, commit (signed with key, or unsigned), push."""
        cmds = [write_lock(owner) if f == "flake.lock" else f"echo $RANDOM >> /root/work/{f}" for f in files]
        sign = "" if key is None else f"-c user.signingkey=/root/{key} "
        cmds.append(f"git -C /root/work add {' '.join(files)}")
        cmds.append(f"git -C /root/work {sign}commit -q {'-S ' if key else '''}-m change")
        cmds.append("git -C /root/work push -q origin HEAD:main")
        machine.succeed(*cmds)
        return machine.succeed("git -C /root/work rev-parse HEAD").strip()

    def head():
        return machine.succeed(f"git -C {flake} rev-parse HEAD").strip()

    def rebuilt():
        return machine.succeed("cat /run/rebuilt 2>/dev/null || true").strip()

    first = commit("alice", "README", "flake.lock")
    machine.succeed(f"git clone -q /srv/origin.git {flake}")

    with subtest("an unsigned tip is refused before the rebuild"):
        commit(None, "README")
        machine.fail("systemctl start nixos-upgrade.service")
        assert head() == first, "the checkout moved on a refused tip"
        assert rebuilt() == "", "the rebuild ran on a refused tip"
        machine.succeed("journalctl -u nixos-upgrade.service | grep -q 'no good signature'")

    with subtest("a stranger's key is refused"):
        commit("stranger", "README")
        machine.fail("systemctl start nixos-upgrade.service")
        assert head() == first

    with subtest("a signed tip is pulled and built, the success metric written"):
        signed = commit("alice", "README")
        machine.succeed("systemctl start nixos-upgrade.service")
        assert head() == signed, "signed tip not pulled"
        assert rebuilt() == signed, "signed tip not built"
        machine.succeed(f"grep -q '^test_nixos_upgrade_last_success_timestamp_seconds [0-9]' {textfiles}/nixos-upgrade.prom")
        machine.succeed(f"promtool check metrics < {textfiles}/nixos-upgrade.prom")

    with subtest("a lock-only commit on a signed tip is pulled"):
        lock = commit("builder", "flake.lock")
        machine.succeed("systemctl start nixos-upgrade.service")
        assert head() == lock

    with subtest("a lock-only commit changing more is refused"):
        commit("alice", "README")
        commit("builder", "flake.lock", "README")
        machine.fail("systemctl start nixos-upgrade.service")
        assert head() == lock
        signed = commit("alice", "README")

    with subtest("a leftover flake.lock is put back before the pull"):
        machine.succeed(f"echo leftover >> {flake}/flake.lock")
        machine.succeed("systemctl start nixos-upgrade.service")
        assert head() == signed
        machine.succeed(f"git -C {flake} diff --quiet")

    with subtest("a lock-only commit repointing an input is refused"):
        commit("builder", "flake.lock", owner="someone")
        machine.fail("systemctl start nixos-upgrade.service")
        assert head() == signed
        machine.succeed("journalctl -u nixos-upgrade.service | grep -q 'node nixpkgs: locked.owner changed'")
        machine.succeed(f"git -C /root/work reset -q --hard {signed}", "git -C /root/work push -q -f origin HEAD:main")

    with subtest("a failed rebuild puts flake.lock back"):
        machine.succeed("touch /run/fail-rebuild")
        machine.fail("systemctl start nixos-upgrade.service")
        machine.succeed("rm /run/fail-rebuild")
        machine.succeed(f"git -C {flake} diff --quiet")

    with subtest("a hold skips the run, without failing it"):
        machine.succeed("rm -f /run/rebuilt")
        machine.succeed("nixos-hold set topic 0123456789abcdef0123456789abcdef01234567 alice@workstation")
        machine.wait_until_succeeds(
            f"grep -q '^test_deploy_hold_since_timestamp_seconds{{branch=\"topic\",commit=\"0123456789abcdef0123456789abcdef01234567\"}} [0-9]' "
            f"{textfiles}/writers/deploy-hold-metrics/deploy-hold.prom", timeout=60)
        machine.succeed(f"promtool check metrics < {textfiles}/writers/deploy-hold-metrics/deploy-hold.prom")
        held = commit("alice", "README")
        machine.succeed("systemctl start nixos-upgrade.service")
        assert head() == signed, "a held host pulled"
        assert rebuilt() == "", "a held host rebuilt"
        machine.succeed("test -e /etc/nixos-hold")
        machine.fail("systemctl is-failed --quiet nixos-upgrade.service")
        machine.succeed("journalctl -u nixos-upgrade.service | grep -q 'not in ${flakeDir}.s HEAD - skipping'")

    with subtest("an armed or running try-confirm rollback skips the run"):
        machine.succeed("nixos-hold clear", "rm -f /run/rebuilt")
        # The units of cli/try-confirm-arm.sh, with a command that stays.
        arm = ("systemd-run --quiet --unit=nixos-confirm-rollback --collect --on-active={}"
               " --timer-property=RemainAfterElapse=no /run/current-system/sw/bin/sleep infinity")
        # Armed; fired, the timer still active next to the rollback; and as
        # the answer "n" or the watchdog leave it, the rollback alone.
        for after, unit, stop_timer, said in (
            ("1h", "timer", False, "its rollback is armed"),
            ("1s", "service", False, "is being rolled back right now"),
            ("1s", "service", True, "is being rolled back right now"),
        ):
            # Only this round's journal: the message of the last one is the same.
            cursor = machine.succeed("journalctl -n 0 --show-cursor").split("cursor: ")[1].strip()
            machine.succeed(arm.format(after))
            machine.wait_until_succeeds(f"systemctl is-active --quiet nixos-confirm-rollback.{unit}")
            if stop_timer:
                machine.succeed("systemctl stop nixos-confirm-rollback.timer")
                machine.fail("systemctl is-active --quiet nixos-confirm-rollback.timer")
            machine.succeed("systemctl start nixos-upgrade.service")
            assert head() == signed, f"pulled: {after} {stop_timer}"
            assert rebuilt() == "", f"rebuilt: {after} {stop_timer}"
            machine.fail("systemctl is-failed --quiet nixos-upgrade.service")
            machine.succeed(f"journalctl -u nixos-upgrade.service --after-cursor='{cursor}' | grep -q '{said}'")
            # One call per unit: since systemd 262, systemctl queues several
            # units as one transaction, and a timer that is already gone
            # would leave the service running.
            machine.execute("systemctl stop nixos-confirm-rollback.timer")
            machine.execute("systemctl stop nixos-confirm-rollback.service")
            machine.wait_until_fails("systemctl is-active --quiet nixos-confirm-rollback.service")
        machine.succeed("nixos-hold set topic 0123456789abcdef0123456789abcdef01234567 alice@workstation")

    with subtest("a merged hold is lifted and the run goes ahead"):
        machine.succeed(f"nixos-hold set topic {signed} alice@workstation")
        machine.succeed("systemctl start nixos-upgrade.service")
        machine.succeed("test ! -e /etc/nixos-hold")
        assert head() == held
        assert rebuilt() == held
        machine.wait_until_succeeds(
            f"! grep -q deploy_hold_since_timestamp_seconds{{ {textfiles}/writers/deploy-hold-metrics/deploy-hold.prom", timeout=60)
  '';
}

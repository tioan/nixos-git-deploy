# A switch inside the nightly upgrade window (tioan/nixlab#1215), in two
# throwaway VMs with nixos-upgrade's rebuild replaced by a stand-in that, like
# nixos-rebuild, starts its switch in the transient unit
# nixos-rebuild-switch-to-configuration.service and records the run.
#
# The window is a runtime drop-in: today's slot a little in the past, the
# last run yesterday, as at 04:09 after a 04:00 slot. Not the clock set back
# to 04:09: systemd moves a slot that lies before the boot to the boot
# (`now - uptime` after any clock change), so a slot must lie after the boot,
# and the spread is minutes instead of 45 so that the slot can.
#   - `before` is the module as it was up to v0.4.1: a new random delay
#     whenever the timer is armed again, no wait for a running switch. Inside
#     the window a switch fires the timer at once, the stand-in's switch
#     collides with the running one, and that switch ends with status 4.
#   - `machine` is the module as it is: reloads and switches inside the
#     window leave the timer's next elapse where it was and start nothing; a
#     run started while a switch is running waits for it, then goes ahead.
{ pkgs, textfileMetrics }:
let
  switchUnit = "nixos-rebuild-switch-to-configuration";

  node =
    { fixed }:
    { lib, ... }:
    {
      imports = [
        textfileMetrics
        ../modules/default.nix
      ];

      config = lib.mkMerge [
        {
          services.textfileMetrics.enable = true;
          services.gitDeploy.hold.enable = true;
          services.gitDeploy.autoUpgrade = {
            enable = true;
            flakeAttr = "machine";
            updateInputs = [ ];
            allowReboot = false;
          };

          # A fixed machine ID gives a fixed delay (FixedRandomDelay hashes it).
          environment.etc."machine-id".text = "5c2ea4b1d6f84f0e9a3b7c1d2e4f6a80\n";

          # Something to switch to and back: a unit that comes and goes,
          # so every switch reloads systemd.
          specialisation.other.configuration.systemd.services.window-dummy.script = "true";

          # No checkout to reset or pull here.
          systemd.services.nixos-upgrade.preStart = lib.mkForce "";
          # The stand-in for the rebuild: a switch in nixos-rebuild's transient
          # unit, which fails to start while another switch holds that name.
          systemd.services.nixos-upgrade.script = lib.mkForce ''
            date +%s >> /run/upgrade-runs
            systemd-run --wait --collect --quiet --service-type=exec --unit=${switchUnit} true
          '';
        }
        (lib.mkIf (!fixed) {
          # Up to v0.4.1.
          systemd.timers.nixos-upgrade.timerConfig.FixedRandomDelay = lib.mkForce false;
          systemd.services.nixos-upgrade.serviceConfig.ExecCondition = lib.mkForce [ ];
        })
      ];
    };
in
pkgs.testers.runNixOSTest {
  name = "upgrade-window";

  nodes.machine = node { fixed = true; };
  nodes.before = node { fixed = false; };

  testScript = ''
    stamp = "/var/lib/systemd/timers/stamp-nixos-upgrade.timer"
    dropin = "/run/systemd/system/nixos-upgrade.timer.d"

    def now(m):
        return int(m.succeed("date +%s").strip())

    def next_elapse(m):
        """The next elapse in epoch seconds; None once a one-off slot fired."""
        out = m.succeed("systemctl show --timestamp=unix -P NextElapseUSecRealtime nixos-upgrade.timer").strip()
        return int(out.lstrip("@")) if out else None

    def settled(m):
        """Wait until no nixos-upgrade run is starting or running."""
        m.wait_until_succeeds(
            "systemctl show -P ActiveState nixos-upgrade.service | grep -qvxE 'activating|active|deactivating'",
            timeout=60,
        )

    def runs(m):
        return len(m.succeed("cat /run/upgrade-runs 2>/dev/null || true").split())

    def arm(m, slot, spread):
        """Today's slot at the epoch second slot, the last run yesterday,
        the timer armed again; nothing recorded yet."""
        when = m.succeed(f"date -u -d @{slot} '+%Y-%m-%d %H:%M:%S UTC'").strip()
        m.succeed(
            "systemctl stop nixos-upgrade.timer",
            # The timer too: arming again and again hits its start limit.
            "systemctl reset-failed nixos-upgrade.service nixos-upgrade.timer",
            "rm -f /run/upgrade-runs",
            f"mkdir -p {dropin} /var/lib/systemd/timers",
            f"printf '[Timer]\\nOnCalendar=\\nOnCalendar={when}\\nRandomizedDelaySec={spread}\\n' > {dropin}/window.conf",
            f"touch -d '1 day ago' {stamp}",
            "systemctl daemon-reload",
            "systemctl start nixos-upgrade.timer",
        )

    toplevels = {}

    def switch(m):
        """A switch the way nixos-rebuild runs it, to the specialisation and
        back in turn; returns its exit status."""
        if m.name not in toplevels:
            base = m.succeed("readlink -f /run/current-system").strip()
            toplevels[m.name] = [base + "/specialisation/other", base]
        target = toplevels[m.name][0]
        toplevels[m.name].reverse()
        status, _ = m.execute(
            "systemd-run --wait --collect --quiet --service-type=exec "
            f"--unit=${switchUnit} {target}/bin/switch-to-configuration test"
        )
        return status

    start_all()
    for m in (machine, before):
        m.wait_for_unit("multi-user.target")
        # Room for a slot after the boot.
        m.wait_until_succeeds("awk '$1 < 150 { exit 1 }' /proc/uptime", timeout=300)

    with subtest("before: a switch inside the window starts the upgrade and fails"):
        # A timer that elapses on its own just before the switch fails the
        # upgrade before switch-to-configuration resets failed units (the
        # switch ends with 0) or takes the unit name first (1). That is not
        # the case under test, try again.
        for attempt in range(5):
            # Slot 90 s ago, spread 3 min: half of all new delays lie in the past.
            # Arming may already fire it; that is no switch, so arm again.
            for _ in range(10):
                arm(before, now(before) - 90, "3min")
                elapse = next_elapse(before)
                if elapse is not None and elapse > now(before) + 5 and runs(before) == 0:
                    break
                settled(before)
            else:
                raise AssertionError("could not arm the timer without it firing")
            for _ in range(10):
                status = switch(before)
                if runs(before) > 0:
                    break
                assert status == 0, f"switch failed ({status}) without the upgrade"
            assert runs(before) > 0, "ten switches inside the window never fired the timer"
            assert status in (0, 1, 4), f"the switch ended with {status}"
            settled(before)
            if status == 4:
                break
            print(f"attempt {attempt}: status {status}, again")
        assert status == 4, f"the colliding switch ended with {status}, not 4"
        before.succeed("systemctl is-failed --quiet nixos-upgrade.service")
        before.succeed("journalctl -u nixos-upgrade.service | grep -q 'already loaded'")

    with subtest("reloads and switches inside the window start nothing"):
        # The fixed delay first, from a slot in the future.
        slot = now(machine) + 3600
        arm(machine, slot, "10min")
        delay = next_elapse(machine) - slot
        assert 120 <= delay < 600, f"fixed delay {delay}s: pick another machine ID"
        # Slot 30 s ago: inside the window, at least 90 s before the run.
        slot = now(machine) - 30
        arm(machine, slot, "10min")
        elapse = next_elapse(machine)
        assert elapse == slot + delay, f"elapse {elapse} is not slot + {delay}"
        for _ in range(20):
            machine.succeed("systemctl daemon-reload")
            assert next_elapse(machine) == elapse, "a reload moved the next elapse"
        for _ in range(2):
            assert switch(machine) == 0, "the switch failed"
            assert next_elapse(machine) == elapse, "a switch moved the next elapse"
        assert now(machine) < elapse, "too slow: the run is due"
        assert runs(machine) == 0, "the timer fired before its time"
        machine.succeed("systemctl stop nixos-upgrade.timer")

    with subtest("a run waits for a running switch, then goes ahead"):
        machine.succeed(
            "systemd-run --collect --quiet --service-type=exec --unit=${switchUnit} sleep 15",
            "systemctl start --no-block nixos-upgrade.service",
        )
        machine.wait_until_succeeds("journalctl -u nixos-upgrade.service | grep -q 'waiting for that switch'", timeout=30)
        assert runs(machine) == 0, "the run did not wait"
        machine.wait_until_succeeds("test -s /run/upgrade-runs", timeout=60)
        machine.wait_until_fails("systemctl is-active --quiet nixos-upgrade.service", timeout=60)
        machine.fail("systemctl is-failed --quiet nixos-upgrade.service")
        machine.succeed("systemctl show -P Result nixos-upgrade.service | grep -qx success")
  '';
}

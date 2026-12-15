# The host side of `nixos-git-deploy try-confirm`, cli/try-confirm-arm.sh and
# cli/try-confirm-keep.sh run as the CLI feeds them over SSH: an
# unconfirmed activation must be rolled back by the timer, a confirmed one
# must stay, and the timer must survive the activation it guards. Also: the
# SSH session that armed the switch closes right away, and root's
# user manager going down with it must not fail the activation. And the
# reboot mode: unconfirmed, the timer reboots into the old generation;
# confirmed, the new one stays and is what boots next. And the watchdog
# (modules/try-confirm-watchdog.nix): an open try cut off from its
# targets takes the way back before the timer; a confirmed one and a brief
# outage are left alone. And the CLI: while a rollback is armed, switch and
# hold-check refuse and name when it fires. Throwaway VMs, no
# secrets; part of `nix flake check` on x86_64-linux.
{ pkgs }:
let
  # What both boot-loader nodes share: an old and a new generation told
  # apart by a marker file, and the scripts in the VM's own store.
  rebootNode = { lib, pkgs, ... }: {
    virtualisation.useBootLoader = true;
    boot.loader.timeout = 0;
    # The arm script reads bootctl's JSON with it.
    environment.systemPackages = [ pkgs.jq ];
    # With a boot loader the VM boots from its own disk image, not from the
    # host's store: the scripts the test script names must be in its closure.
    system.extraDependencies = [
      "${../cli/try-confirm-arm.sh}"
      "${../cli/try-confirm-keep.sh}"
    ];
    specialisation.new.configuration.environment.etc."try-confirm-generation".text =
      lib.mkForce "new\n";
    environment.etc."try-confirm-generation".text = "old\n";
  };
in
pkgs.testers.runNixOSTest {
  name = "try-confirm";

  nodes.machine = { lib, pkgs, ... }: {
    # The CLI arms over SSH as root; so does the user-manager case below.
    services.openssh.enable = true;
    environment.systemPackages = [ (pkgs.callPackage ../cli/package.nix { }) ];
    # Root's user manager takes a while to stop, so that its teardown after
    # the arming session closes overlaps the activation every time instead
    # of by chance (a 17 s activation was enough to hit it).
    systemd.user.services.try-confirm-slow-stop = {
      wantedBy = [ "default.target" ];
      serviceConfig = {
        ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
        ExecStop = "${pkgs.coreutils}/bin/sleep 30";
        TimeoutStopSec = 60;
      };
    };
    # The generation under test: a marker file and a timer of its own, so
    # the activation has timers.target and changed units to work through.
    specialisation.new.configuration = {
      environment.etc."try-confirm-generation".text = lib.mkForce "new\n";
      systemd.timers.try-confirm-dummy = {
        wantedBy = [ "timers.target" ];
        timerConfig.OnCalendar = "daily";
      };
      systemd.services.try-confirm-dummy.script = "true";
      # Hold the activation until root's user manager is on its way down -
      # logind stops it 10 s (UserStopDelaySec) after root's last session -
      # so the user units are reloaded against a dying manager. Bounded:
      # when the manager stays up (the fix) or never ran, go on.
      system.activationScripts.tryConfirmWaitForUserManager.text = ''
        for _ in $(seq 60); do
          [ "$(${pkgs.systemd}/bin/systemctl show -P ActiveState user@0.service)" = active ] || break
          sleep 0.5
        done
        # What the user-manager case checks: the user manager's state and the
        # session classes while the user units are about to be reloaded.
        {
          echo "user@0 $(${pkgs.systemd}/bin/systemctl show -P ActiveState user@0.service)"
          for s in $(${pkgs.systemd}/bin/loginctl list-sessions --no-legend | ${pkgs.gawk}/bin/awk '{print $1}'); do
            echo "class $(${pkgs.systemd}/bin/loginctl show-session "$s" -P Class)"
          done
        } > /run/try-confirm-activation
      '';
    };
    environment.etc."try-confirm-generation".text = "old\n";
  };

  # The reboot mode needs a real boot loader: a test VM without one boots its
  # built configuration through -kernel whatever the boot default says, and
  # would come back "old" for the wrong reason. One node per loader family
  # the arm script tells apart: systemd-boot (lanzaboote reads the same
  # through bootctl) and GRUB on BIOS.
  nodes.sdboot = { ... }: {
    imports = [ rebootNode ];
    virtualisation.useEFIBoot = true;
    boot.loader.systemd-boot.enable = true;
    boot.loader.efi.canTouchEfiVariables = true;
  };
  nodes.grubboot = { pkgs, ... }: {
    imports = [ rebootNode ];
    boot.loader.grub.enable = true;
    # grub-editenv, for the one-time entry the refusal case sets.
    environment.systemPackages = [ pkgs.grub2 ];
  };

  # The watchdog's node: systemd-boot as above, its one neighbour `peer` both
  # the mesh target and the default gateway (v4 and v6). Three generations:
  # old, a harmless new one and one that cuts the node off, as a broken
  # network change would.
  # Cut off means every interface but lo: the driver's user-mode NIC (eth0)
  # brings default routes of its own, whose next hops answer pings too.
  nodes.peer = { };
  nodes.wdboot =
    {
      lib,
      nodes,
      pkgs,
      ...
    }:
    {
      imports = [
        rebootNode
        ../modules/try-confirm-watchdog.nix
      ];
      virtualisation.useEFIBoot = true;
      boot.loader.systemd-boot.enable = true;
      boot.loader.efi.canTouchEfiVariables = true;
      networking.defaultGateway = {
        address = nodes.peer.networking.primaryIPAddress;
        interface = "eth1";
      };
      networking.defaultGateway6 = {
        address = nodes.peer.networking.primaryIPv6Address;
        interface = "eth1";
      };
      environment.systemPackages = [ pkgs.iptables ];
      services.gitDeploy.tryConfirm.watchdog = {
        enable = true;
        targets = [ "peer" ];
        checkInterval = 5;
        cutOffAfter = 60;
      };
      specialisation.cut.configuration = {
        environment.etc."try-confirm-generation".text = lib.mkForce "cut\n";
        systemd.services.try-confirm-cut = {
          wantedBy = [ "multi-user.target" ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
          };
          path = [ pkgs.iptables ];
          script = ''
            iptables -I OUTPUT ! -o lo -j DROP
            ip6tables -I OUTPUT ! -o lo -j DROP
          '';
        };
      };
    };

  testScript = ''
    # The windows are wide on purpose: a loaded build host can stall the
    # test driver for tens of seconds between two commands, and a 1 min
    # timer then fires before the test's next step.
    arm = "${../cli/try-confirm-arm.sh}"
    keep = "${../cli/try-confirm-keep.sh}"

    machine.wait_for_unit("multi-user.target")
    machine.wait_for_unit("sshd.service")
    machine.succeed("mkdir -p -m 700 /root/.ssh && ssh-keygen -q -t ed25519 -N ''' -f /root/.ssh/id_ed25519")
    machine.succeed("cp /root/.ssh/id_ed25519.pub /root/.ssh/authorized_keys")
    ssh = "ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@localhost"
    old = machine.succeed("readlink -f /run/current-system").strip()
    new = machine.succeed("readlink -f /run/current-system/specialisation/new").strip()

    def generation():
        return machine.succeed("cat /etc/try-confirm-generation").strip()

    def activated():
        machine.wait_until_succeeds(
            "systemctl show -P ActiveState,Result nixos-confirm-activate.service"
            " | paste -sd/ | grep -qx inactive/success", timeout=120)
        assert machine.succeed("readlink -f /run/current-system").strip() == new
        assert generation() == "new"

    # The activation's session starts root's user manager, and the slow
    # stop above outlasts it; a switch from here meanwhile would hit the
    # dying manager like the case below. Each case starts without one.
    def no_user_manager():
        # Not is-active: that already fails while it is still deactivating.
        machine.wait_until_succeeds(
            "systemctl show -P ActiveState user@0.service | grep -qxE 'inactive|failed'", timeout=120)

    def rolled_back():
        machine.wait_until_succeeds(f"test \"$(readlink -f /run/current-system)\" = {old}", timeout=300)
        machine.wait_until_succeeds("test \"$(cat /etc/try-confirm-generation)\" = old", timeout=30)
        machine.wait_until_fails("systemctl is-active --quiet nixos-confirm-rollback.service", timeout=60)
        machine.fail("systemctl is-active --quiet nixos-confirm-rollback.timer")

    with subtest("the arming SSH session closes, root's user manager goes down"):
        no_user_manager()
        machine.succeed(f"{ssh} bash -s -- {new} 10 < {arm}")
        machine.wait_until_fails("systemctl is-active --quiet nixos-confirm-activate.service", timeout=150)
        state = machine.succeed(
            "systemctl show -P ActiveState,Result,ExecMainStatus nixos-confirm-activate.service | paste -sd/").strip()
        assert state == "inactive/success/0", \
            state + "\n" + machine.succeed("journalctl -u nixos-confirm-activate --no-pager | tail -20")
        activated()
        seen = machine.succeed("cat /run/try-confirm-activation").splitlines()
        # The activation's own session kept the user manager up ...
        assert "user@0 active" in seen, seen
        # ... and is explicitly "background": the default for a root session
        # without a TTY, "background-light", does not start the user manager.
        assert "class background" in seen, seen
        # The answer "n": roll back now, as the recipe does.
        machine.succeed("systemctl start --no-block nixos-confirm-rollback.service"
                        " && systemctl stop nixos-confirm-rollback.timer")
        rolled_back()
        # The activation's session ends with it: nothing keeps root's user
        # manager running afterwards.
        no_user_manager()

    with subtest("unconfirmed: the timer survives the activation and rolls back"):
        no_user_manager()
        machine.succeed(f"bash -s -- {new} 3 < {arm}")
        activated()
        machine.succeed("systemctl is-active --quiet nixos-confirm-rollback.timer")
        rolled_back()

    with subtest("the CLI refuses while a rollback is armed"):
        no_user_manager()
        machine.succeed("printf 'Host localhost\\n StrictHostKeyChecking no\\n UserKnownHostsFile /dev/null\\n' > /root/.ssh/config")
        # Passes, without a hold and without nixos-hold on the host.
        machine.succeed("nixos-git-deploy hold-check root@localhost")
        machine.succeed("systemd-run --quiet --unit=nixos-confirm-rollback --collect --on-active=1h"
                        " --timer-property=RemainAfterElapse=no /run/current-system/sw/bin/true")
        # switch refuses before anything is built: there is no flake here.
        for cmd in ("hold-check root@localhost", "switch .#machine root@localhost"):
            out = machine.fail(f"nixos-git-deploy {cmd} 2>&1")
            assert "its rollback is armed" in out, out
            assert "nixos-confirm-rollback.timer" in out and "NEXT" in out, out
            assert "refusing to touch root@localhost" in out, out
        machine.succeed("systemctl stop nixos-confirm-rollback.timer")
        machine.succeed("nixos-git-deploy hold-check root@localhost")

    with subtest("keep refuses without an armed timer"):
        no_user_manager()
        machine.succeed(f"{new}/bin/switch-to-configuration test")
        out = machine.fail(f"bash -s -- {new} < {keep} 2>&1")
        assert "not active" in out, out
        no_user_manager()
        machine.succeed(f"{old}/bin/switch-to-configuration test")

    with subtest("confirmed: the new generation stays past the deadline"):
        no_user_manager()
        machine.succeed(f"bash -s -- {new} 3 < {arm}")
        activated()
        machine.succeed(f"NIXOS_NO_CHECK=1 bash -s -- {new} < {keep}")
        machine.fail("systemctl is-active --quiet nixos-confirm-rollback.timer")
        assert machine.succeed("readlink -f /nix/var/nix/profiles/system").strip() == new
        machine.sleep(200)
        assert machine.succeed("readlink -f /run/current-system").strip() == new
        assert generation() == "new"

    # --- reboot mode, once per boot loader ---
    def reboot_cases(r, set_oneshot, clear_oneshot):
        r.wait_for_unit("multi-user.target")
        r_old = r.succeed("readlink -f /run/current-system").strip()
        r_new = r.succeed("readlink -f /run/current-system/specialisation/new").strip()
        # The image's boot entries were built without a system profile on
        # the VM; give it the one a deployed host has: the running generation.
        r.succeed(f"nix-env --profile /nix/var/nix/profiles/system --set {r_old}")

        def runs(path, marker):
            assert r.succeed("readlink -f /run/current-system").strip() == path
            assert r.succeed("cat /etc/try-confirm-generation").strip() == marker

        def activated():
            r.wait_until_succeeds(
                "systemctl show -P ActiveState,Result nixos-confirm-activate.service"
                " | paste -sd/ | grep -qx inactive/success", timeout=120)
            runs(r_new, "new")

        with subtest(f"{r.name}: reboot mode refuses when a reboot would not land in the running generation"):
            set_oneshot(r)
            out = r.fail(f"bash -s -- {r_new} 1 reboot < {arm} 2>&1")
            assert "would not land" in out, out
            r.fail("systemctl is-active --quiet nixos-confirm-rollback.timer")
            runs(r_old, "old")
            clear_oneshot(r)
            out = r.fail(f"bash -s -- {r_new} 1 bogus < {arm} 2>&1")
            assert "switch or reboot" in out, out

        with subtest(f"{r.name}: reboot mode, unconfirmed: the timer reboots into the old generation"):
            r.succeed(f"bash -s -- {r_new} 3 reboot < {arm}")
            activated()
            r.succeed("systemctl is-active --quiet nixos-confirm-rollback.timer")
            # The test driver starts QEMU with -no-reboot: the guest's reboot
            # ends the VM, start() boots it again from its disk and loader.
            r.wait_for_shutdown()
            r.start()
            r.wait_for_unit("multi-user.target")
            runs(r_old, "old")
            # Transient units do not survive the reboot: nothing is left armed.
            r.fail("systemctl is-active --quiet nixos-confirm-rollback.timer")

        with subtest(f"{r.name}: reboot mode, confirmed: the new generation stays and boots next"):
            # Confirmed by hand, long before the window ends; that a confirmed
            # try outlives its deadline is the switch-mode case above.
            r.succeed(f"bash -s -- {r_new} 10 reboot < {arm}")
            activated()
            r.succeed(f"NIXOS_NO_CHECK=1 bash -s -- {r_new} < {keep}")
            r.fail("systemctl is-active --quiet nixos-confirm-rollback.timer")
            runs(r_new, "new")
            r.shutdown()
            r.start()
            r.wait_for_unit("multi-user.target")
            runs(r_new, "new")
        r.shutdown()

    # systemd-boot: a one-shot entry (EFI variable) on the new generation.
    # Found by its init= path, not its id: up to 26.05 the id was
    # nixos-generation-1-specialisation-new.conf, from 26.11 on it is
    # nixos-<contents hash>.conf.
    def sd_set(r):
        r_new = r.succeed("readlink -f /run/current-system/specialisation/new").strip()
        entry = r.succeed(
            "bootctl list --json=short | jq -r --arg init 'init=" + r_new + "/init'"
            " 'map(select(.options // \"\" | split(\" \") | index($init))) | .[0].id'").strip()
        assert entry != "null", r.succeed("bootctl list --no-pager")
        r.succeed(f"bootctl set-oneshot {entry}")

    def sd_clear(r):
        r.succeed("bootctl set-oneshot \"\"")

    # GRUB: what grub-reboot writes, a next_entry in grubenv.
    def grub_set(r):
        r.succeed("test -f /boot/grub/grubenv || grub-editenv /boot/grub/grubenv create")
        r.succeed("grub-editenv /boot/grub/grubenv set next_entry=1")

    def grub_clear(r):
        r.succeed("grub-editenv /boot/grub/grubenv unset next_entry")

    reboot_cases(sdboot, sd_set, sd_clear)
    reboot_cases(grubboot, grub_set, grub_clear)

    # --- the watchdog ---
    import time

    def watchdog_cases(r):
        peer.wait_for_unit("multi-user.target")
        r.wait_for_unit("multi-user.target")
        r.wait_until_succeeds("ping -c 1 -W 1 peer", timeout=60)
        r_old = r.succeed("readlink -f /run/current-system").strip()
        r_new = r.succeed("readlink -f /run/current-system/specialisation/new").strip()
        r_cut = r.succeed("readlink -f /run/current-system/specialisation/cut").strip()
        r.succeed(f"nix-env --profile /nix/var/nix/profiles/system --set {r_old}")
        block = "iptables -I OUTPUT ! -o lo -j DROP && ip6tables -I OUTPUT ! -o lo -j DROP"
        unblock = "iptables -D OUTPUT ! -o lo -j DROP && ip6tables -D OUTPUT ! -o lo -j DROP"
        watchdog_active = "systemctl is-active --quiet nixos-confirm-watchdog.service"

        def runs(path, marker):
            assert r.succeed("readlink -f /run/current-system").strip() == path
            assert r.succeed("cat /etc/try-confirm-generation").strip() == marker

        def activated(path, marker):
            r.wait_until_succeeds(
                "systemctl show -P ActiveState,Result nixos-confirm-activate.service"
                " | paste -sd/ | grep -qx inactive/success", timeout=120)
            runs(path, marker)

        # The answer "n" in switch mode, as the recipe gives it.
        def answer_no():
            r.succeed("systemctl start --no-block nixos-confirm-rollback.service"
                      " && systemctl stop nixos-confirm-rollback.timer")
            r.wait_until_succeeds("test \"$(cat /etc/try-confirm-generation)\" = old", timeout=150)
            r.wait_until_fails("systemctl is-active --quiet nixos-confirm-rollback.service", timeout=60)
            runs(r_old, "old")
            # Bound to the timer: gone with it.
            r.wait_until_fails(watchdog_active, timeout=30)

        with subtest("watchdog: left out when no target answers, or the try is too short"):
            r.succeed(block)
            out = r.succeed(f"bash -s -- {r_new} 5 < {arm} 2>&1")
            assert "none of its targets answers" in out, out
            r.fail(watchdog_active)
            r.succeed(unblock)
            activated(r_new, "new")
            answer_no()
            out = r.succeed(f"bash -s -- {r_new} 2 < {arm} 2>&1")
            assert "not two minutes longer" in out, out
            r.fail(watchdog_active)
            activated(r_new, "new")
            answer_no()

        with subtest("watchdog: a brief outage below the cut-off changes nothing"):
            out = r.succeed(f"bash -s -- {r_new} 5 < {arm} 2>&1")
            assert "watchdog on" in out, out
            activated(r_new, "new")
            r.succeed(watchdog_active)
            r.succeed(block)
            r.sleep(25)
            r.succeed(unblock)
            r.wait_until_succeeds(
                "journalctl -u nixos-confirm-watchdog --no-pager | grep -q 'reachable again'", timeout=30)
            # Past the cut-off as counted from the outage's start.
            r.sleep(60)
            runs(r_new, "new")
            r.succeed(watchdog_active)
            r.succeed("systemctl is-active --quiet nixos-confirm-rollback.timer")
            answer_no()

        with subtest("watchdog: a confirmed try is not watched"):
            out = r.succeed(f"bash -s -- {r_new} 5 < {arm} 2>&1")
            assert "watchdog on" in out, out
            activated(r_new, "new")
            r.succeed(f"NIXOS_NO_CHECK=1 bash -s -- {r_new} < {keep}")
            r.fail(watchdog_active)
            r.fail("systemctl is-active --quiet nixos-confirm-rollback.timer")
            r.succeed(block)
            r.sleep(90)
            runs(r_new, "new")
            r.succeed(unblock)
            # The old generation as running generation and boot default
            # again, for the next case.
            r.succeed(f"nix-env --profile /nix/var/nix/profiles/system --set {r_old}"
                      f" && NIXOS_NO_CHECK=1 {r_old}/bin/switch-to-configuration boot"
                      f" && {r_old}/bin/switch-to-configuration test")
            runs(r_old, "old")

        with subtest("watchdog: an open try cut off reboots into the old generation before the timer"):
            armed = time.monotonic()
            out = r.succeed(f"bash -s -- {r_cut} 5 reboot < {arm} 2>&1")
            assert "watchdog on" in out, out
            activated(r_cut, "cut")
            r.wait_for_shutdown()
            took = time.monotonic() - armed
            # The timer would have rebooted after 300 s.
            assert took < 240, f"rebooted {took:.0f} s after arming - the timer's, not the watchdog's"
            r.start()
            r.wait_for_unit("multi-user.target")
            runs(r_old, "old")
            r.succeed("journalctl -b -1 -u nixos-confirm-watchdog --no-pager"
                      " | grep -q 'unreachable for .* taking the try.s way back'")
            r.fail(watchdog_active)
            r.fail("systemctl is-active --quiet nixos-confirm-rollback.timer")
        r.shutdown()

    watchdog_cases(wdboot)
  '';
}

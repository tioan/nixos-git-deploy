# The nightly prebuild (modules/prebuild.nix) in a throwaway VM: a local
# origin signed with nixpkgs' snakeoil keys (alice trusted, the builder
# lock-only, as the hosts would have them), and a small flake without
# nixpkgs whose two "hosts" and checks are plain /bin/sh derivations, with
# one input in a local repo that the run updates. Checks that
#   - a moved input is built for every host, checked, uploaded and pushed as
#     a signed lock-only commit that the hosts' verified pull accepts; the
#     checks named by vmTestsAttr run after the push; a check that needs the
#     .drv file of another derivation evaluates; metrics are written;
#   - a night with nothing new pushes nothing and still succeeds, and drops
#     the link of a host no longer built;
#   - a host that fails to build or to evaluate (named, though all hosts
#     come from one evaluation and one build), a failing check (built once
#     more alone, the others not) or a failing upload holds the lock back
#     and leaves the checkout clean;
#   - an upstream that moved during the run is rebased onto when it is
#     signed, and refused when it is not;
#   - a lock commit that could not be pushed (upstream refused, origin
#     unreachable) is reset, so this host's own pull and the next run go
#     through once upstream moved on;
#   - an optional input group goes into the lock when its build passes,
#     and when it fails only the group is reset while the rest is pushed,
#     with metrics either way, which promtool accepts.
{ pkgs, textfileMetrics }:
let
  keys = import (pkgs.path + "/nixos/tests/ssh-keys.nix") pkgs;
  inherit (pkgs.stdenv.hostPlatform) system;
  flakeDir = "/var/lib/flake";
  textfiles = "/var/lib/prometheus-node-exporter-text-files";

  # The flake under test. A file broken-<name> in it makes that host or
  # check fail.
  flake = pkgs.writeText "flake.nix" ''
    {
      inputs.dep = {
        url = "git+file:///srv/dep";
        flake = false;
      };
      inputs.extra = {
        url = "git+file:///srv/extra";
        flake = false;
      };
      outputs =
        { self, dep, extra }:
        let
          sh = name: cmd: derivation {
            inherit name;
            system = "${system}";
            builder = "/bin/sh";
            args = [ "-c" cmd ];
          };
          run = name: if builtins.pathExists (./. + "/broken-''${name}") then "exit 1" else "echo ''${dep.rev} > $out";
          # A file noeval-<name> makes that host fail to evaluate.
          host = name: {
            config.system.build.toplevel =
              if builtins.pathExists (./. + "/noeval-''${name}") then throw "noeval" else sh name (run name);
          };
        in
        {
          nixosConfigurations = {
            a = host "a";
            b = host "b";
          };
          checks."${system}" = {
            gate = sh "gate" (run "gate");
            other = sh "other" (run "other");
            slow = sh "slow" (run "slow");
            # Needs the closure of inner's .drv file to evaluate, a new one
            # with every moved dep.
            deep = sh "deep" "echo ''${(sh "inner" (run "inner")).drvPath} > $out";
          };
          lib.vmTestsAfterPush = [ "slow" "deep" ];
          # The optional group's build.
          packages."${system}".extra = sh "extra" (
            if builtins.pathExists ./broken-extra then "exit 1" else "echo ''${extra.rev} > $out"
          );
        };
    }
  '';

  # The upload: records its arguments. With /run/upload-fail it fails once.
  # With /run/race it first pushes a commit to the origin, as a workstation
  # would in the middle of the run - signed by alice, or with
  # /run/race-unsigned unsigned. Outside the unit's git environment, which
  # would sign as the builder. With /run/origin-gone it moves the origin away,
  # so that push and fetch fail; the test script puts it back.
  upload = pkgs.writeShellScript "upload" ''
    printf '%s\n' "$@" > /run/uploaded
    if [ -e /run/origin-gone ]; then
      rm /run/origin-gone
      mv /srv/origin.git /srv/origin.gone
    fi
    if [ -e /run/upload-fail ]; then
      rm /run/upload-fail
      exit 1
    fi
    if [ -e /run/race ]; then
      rm /run/race
      env -i PATH="$PATH" HOME=/root ${pkgs.bash}/bin/bash -euc '
        cd /root/work
        git pull -q --ff-only origin main
        echo race >> README
        git add README
        if [ -e /run/race-unsigned ]; then
          git commit -q -m race
        else
          git -c user.signingkey=/root/alice commit -q -S -m race
        fi
        git push -q origin HEAD:main
      '
    fi
  '';
in
pkgs.testers.runNixOSTest {
  name = "prebuild";

  nodes.machine =
    { lib, pkgs, ... }:
    {
      imports = [
        textfileMetrics
        ../modules/default.nix
      ];

      virtualisation.memorySize = 2048;
      nix.settings = {
        experimental-features = [
          "nix-command"
          "flakes"
        ];
        flake-registry = "";
      };

      services.textfileMetrics = {
        enable = true;
        metricPrefix = "test_";
      };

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
          lockOnlyInputs = [
            "dep"
            "extra"
          ];
        };
      };
      systemd.timers.nixos-upgrade.wantedBy = lib.mkForce [ ];

      services.gitDeploy.prebuild = {
        enable = true;
        updateInputs = [ "dep" ];
        signingKeyFile = "/root/builder";
        uploadCommand = "${upload}";
        optionalGroups.extra = {
          inputs = [ "extra" ];
          build = [ "packages.${system}.extra" ];
        };
        flakeCheck = {
          enable = true;
          vmTestsAttr = "lib.vmTestsAfterPush";
          maxJobs = 1;
        };
      };
      # Only started by the test script.
      systemd.timers.git-deploy-prebuild.wantedBy = lib.mkForce [ ];

      environment.systemPackages = [
        pkgs.openssh
        pkgs.jq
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
    flake = "${flakeDir}"
    textfiles = "${textfiles}"
    group_link = "/var/lib/git-deploy-prebuild/groups/extra/1-1"

    machine.wait_for_unit("multi-user.target")
    machine.succeed(
        "install -m 0600 ${keys.snakeOilEd25519PrivateKey} /root/alice",
        "install -m 0600 ${keys.snakeOilPrivateKey} /root/builder",
        # ssh-keygen -Y sign needs the public half next to a PEM key.
        "echo '${keys.snakeOilEd25519PublicKey}' > /root/alice.pub",
        "echo '${keys.snakeOilPublicKey}' > /root/builder.pub",
        "git init -q /srv/dep",
        "git init -q /srv/extra",
        "git init -q --bare /srv/origin.git",
        "git clone -q /srv/origin.git /root/work",
    )

    def move_dep():
        machine.succeed("echo $RANDOM >> /srv/dep/data && git -C /srv/dep add data && git -C /srv/dep commit -q -m dep")

    def move_extra():
        machine.succeed("echo $RANDOM >> /srv/extra/data && git -C /srv/extra add data && git -C /srv/extra commit -q -m extra")

    def locked(rev, name):
        return machine.succeed(
            f"git -C /srv/origin.git show {rev}:flake.lock | jq -r .nodes.{name}.locked.rev").strip()

    def commit(key, *cmds):
        """Run cmds in the work clone, commit everything (signed with key, or unsigned), push."""
        sign = "" if key is None else f"-c user.signingkey=/root/{key} "
        machine.succeed(
            "git -C /root/work pull -q --ff-only origin main || true",
            *[f"cd /root/work && {c}" for c in cmds],
            "git -C /root/work add -A",
            f"git -C /root/work {sign}commit -q {'-S ' if key else '''}-m change",
            "git -C /root/work push -q origin HEAD:main",
        )
        return origin()

    def origin():
        return machine.succeed("git -C /srv/origin.git rev-parse main").strip()

    def prebuild_ok():
        machine.succeed("systemctl start git-deploy-prebuild.service")

    def prebuild_fails():
        machine.fail("systemctl start git-deploy-prebuild.service")
        machine.succeed(f"git -C {flake} diff --quiet")

    def head():
        return machine.succeed(f"git -C {flake} rev-parse HEAD").strip()

    def reset_to(before):
        """The checkout is back on before, clean, without the unpushed mark."""
        assert head() == before, "lock commit left in the checkout"
        machine.succeed(
            f"test -z \"$(git -C {flake} status --porcelain)\"",
            "test ! -e /var/lib/git-deploy-prebuild/unpushed",
            "journalctl -u git-deploy-prebuild.service | grep -q 'flake.lock not pushed - resetting'",
        )

    def lock_only_on(parent):
        """origin's main is a lock-only commit on parent that the hosts accept."""
        tip = origin()
        machine.succeed(
            f"test \"$(git -C /srv/origin.git rev-parse {tip}^)\" = {parent}",
            f"test \"$(git -C /srv/origin.git diff --name-only {tip}^ {tip})\" = flake.lock",
            f"cd {flake} && git fetch -q && auto-upgrade-git-pull --verify {tip}",
        )
        return tip

    move_dep()
    move_extra()
    # Untracked files are invisible to a git flake: add before locking.
    first = commit("alice", "cp ${flake} flake.nix", "echo test > README", "git add -A", "nix flake lock")
    machine.succeed(f"git clone -q /srv/origin.git {flake}")

    with subtest("a moved input is built, checked, uploaded and pushed as a lock-only commit"):
        move_dep()
        prebuild_ok()
        lock = lock_only_on(first)
        machine.succeed("grep -c /var/lib/git-deploy-prebuild/systems/ /run/uploaded | grep -qx 2")
        machine.succeed("test -L /var/lib/git-deploy-prebuild/systems/a -a -L /var/lib/git-deploy-prebuild/systems/b")
        machine.succeed(f"grep -q '^test_git_deploy_prebuild_last_success_timestamp_seconds [0-9]' {textfiles}/git-deploy-prebuild.prom")
        machine.succeed(f"grep -q '^test_flake_check_failed_checks{{part=\"gate\"}} 0$' {textfiles}/flake-check-gate.prom")
        machine.wait_until_succeeds(
            f"grep -q '^test_flake_check_failed_checks{{part=\"vm\"}} 0$' {textfiles}/flake-check-vm.prom", timeout=120)
        machine.succeed("journalctl -u git-deploy-flake-check-vm.service | grep -q 'git-deploy-flake-check-vm: slow'")

    with subtest("an optional group whose build passes goes into the lock"):
        move_extra()
        extra_rev = machine.succeed("git -C /srv/extra rev-parse HEAD").strip()
        prebuild_ok()
        lock = lock_only_on(lock)
        assert locked(lock, "extra") == extra_rev, "the group's update is not in the lock"
        machine.succeed("grep -q /var/lib/git-deploy-prebuild/groups/extra/ /run/uploaded")
        machine.succeed(f"grep -q '^test_git_deploy_prebuild_group_success{{group=\"extra\"}} 1$' {textfiles}/git-deploy-prebuild-group-extra.prom")
        # The kept link is a GC root itself: a garbage collection leaves the
        # output there for the nights the group fails.
        machine.succeed(
            f"nix-store --query --roots $(readlink {group_link}) | grep -qF '{group_link} -> '",
            f"! nix-store --delete $(readlink {group_link})",
            f"test -e {group_link}",
        )

    with subtest("a night with nothing new pushes nothing, a stale host link goes"):
        machine.succeed("ln -s /var/empty /var/lib/git-deploy-prebuild/systems/gone")
        prebuild_ok()
        assert origin() == lock, "pushed without a change"
        machine.succeed("test ! -L /var/lib/git-deploy-prebuild/systems/gone")
        machine.fail("grep -q systems/gone /run/uploaded")

    with subtest("a failing optional group is reset, the rest is pushed"):
        base = commit("alice", "touch broken-extra")
        extra_before = locked(base, "extra")
        move_dep()
        move_extra()
        dep_rev = machine.succeed("git -C /srv/dep rev-parse HEAD").strip()
        prebuild_ok()
        lock = lock_only_on(base)
        assert locked(lock, "dep") == dep_rev, "the core update was not pushed"
        assert locked(lock, "extra") == extra_before, "the failed group's update went into the lock"
        machine.succeed("journalctl -u git-deploy-prebuild.service | grep -q 'optional group extra failed'")
        machine.succeed(f"grep -q '^test_git_deploy_prebuild_group_success{{group=\"extra\"}} 0$' {textfiles}/git-deploy-prebuild-group-extra.prom")
        machine.succeed(f"grep -q '^test_git_deploy_prebuild_group_last_success_timestamp_seconds{{group=\"extra\"}} [0-9]' {textfiles}/git-deploy-prebuild-group-extra.prom")
        # Every file the prebuild writes passes promtool's lint.
        machine.succeed(
            f"for f in {textfiles}/git-deploy-prebuild.prom {textfiles}/git-deploy-prebuild-group-extra.prom "
            f"{textfiles}/flake-check-gate.prom {textfiles}/flake-check-vm.prom; do promtool check metrics < $f || exit 1; done")
        # Last night's outputs stay uploaded and GC roots.
        machine.succeed("grep -q /var/lib/git-deploy-prebuild/groups/extra/ /run/uploaded")

    with subtest("a failing group whose last output is gone does not hold the rest back"):
        base = origin()
        machine.succeed(f"ln -sfn /nix/store/00000000000000000000000000000000-gone {group_link}")
        move_dep()
        prebuild_ok()
        lock = lock_only_on(base)
        machine.fail("grep -q groups/extra/ /run/uploaded")
        machine.succeed(
            "grep -c /var/lib/git-deploy-prebuild/systems/ /run/uploaded | grep -qx 2",
            f"test ! -L {group_link}",
            "journalctl -u git-deploy-prebuild.service | grep -q 'groups/extra/1-1 is gone from the store - not uploaded'",
        )
        commit("alice", "git rm -q broken-extra")

    with subtest("a host that fails to build holds the lock back"):
        broken = commit("alice", "touch broken-b")
        move_dep()
        prebuild_fails()
        assert origin() == broken, "pushed a lock a host failed to build"
        machine.succeed("journalctl -u git-deploy-prebuild.service | grep -q 'failed to build: b'")

    with subtest("a host that does not evaluate is named and holds the lock back"):
        broken = commit("alice", "git rm -q broken-b", "touch noeval-a")
        prebuild_fails()
        assert origin() == broken, "pushed a lock a host failed to evaluate on"
        machine.succeed(
            "journalctl -u git-deploy-prebuild.service | grep -q 'evaluating nixosConfigurations in one go failed'",
            "journalctl -u git-deploy-prebuild.service | grep -q 'failed to build: a - '",
        )

    with subtest("a failing check holds the lock back"):
        broken = commit("alice", "git rm -q noeval-a", "touch broken-gate")
        prebuild_fails()
        assert origin() == broken, "pushed a lock a check failed on"
        machine.succeed(f"grep -q '^test_flake_check_failed_checks{{part=\"gate\"}} 1$' {textfiles}/flake-check-gate.prom")
        # Only the failed check runs again, alone.
        machine.succeed("journalctl -u git-deploy-prebuild.service | grep -q 'check gate failed, once more alone'")
        machine.fail("journalctl -u git-deploy-prebuild.service | grep -q 'check other failed'")
        fixed = commit("alice", "git rm -q broken-gate")

    with subtest("a failing upload holds the lock back"):
        move_dep()
        machine.succeed("touch /run/upload-fail")
        prebuild_fails()
        assert origin() == fixed, "pushed a lock whose upload failed"

    with subtest("a signed upstream that moved during the run is rebased onto"):
        move_dep()
        machine.succeed("touch /run/race")
        prebuild_ok()
        race = machine.succeed("git -C /srv/origin.git rev-parse main^").strip()
        assert race != fixed, "no race commit"
        lock_only_on(race)
        machine.succeed("journalctl -u git-deploy-prebuild.service | grep -q 'pushed after rebasing onto upstream'")

    with subtest("an unsigned upstream that moved during the run is refused, the checkout reset"):
        move_dep()
        before = head()
        machine.succeed("touch /run/race /run/race-unsigned")
        prebuild_fails()
        unsigned = origin()
        machine.succeed(f"test \"$(git -C /srv/origin.git log -1 --format=%s {unsigned})\" = race")
        machine.succeed("journalctl -u git-deploy-prebuild.service | grep -q 'could not push flake.lock'")
        reset_to(before)

    with subtest("after a refused push, this host's own pull follows a moved upstream"):
        # The unsigned commit taken back, as its author would; then a signed one.
        machine.succeed(
            f"git -C /srv/origin.git update-ref refs/heads/main {before}",
            f"git -C /root/work reset -q --hard {before}",
            "rm /run/race-unsigned",
        )
        moved = commit("alice", "echo moved >> README")
        machine.succeed(f"auto-upgrade-git-pull {flake}")
        assert head() == moved, "the pull did not fast-forward"

    with subtest("an unreachable origin: the checkout is reset, the next run pushes onto a moved upstream"):
        move_dep()
        before = head()
        machine.succeed("touch /run/origin-gone")
        prebuild_fails()
        reset_to(before)
        machine.succeed("mv /srv/origin.gone /srv/origin.git")
        moved = commit("alice", "echo moved again >> README")
        prebuild_ok()
        lock_only_on(moved)
        machine.fail("journalctl -u git-deploy-prebuild.service | grep -q 'no rebase in progress'")
  '';
}

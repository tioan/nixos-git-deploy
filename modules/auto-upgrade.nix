# services.gitDeploy.autoUpgrade: nightly `nixos-rebuild switch --flake
# <flakeDir>#<flakeAttr>` via system.autoUpgrade, optionally after
# fast-forwarding the checkout the flake lives in to a verified upstream
# commit (pkgs/auto-upgrade-git-pull.nix). It never commits or pushes: a
# flake.lock changed by `updateInputs` is built and switched, then reset at
# the next start. With services.gitDeploy.hold enabled, a held host skips
# the run (modules/hold.nix), and so does a host with an unconfirmed
# try-confirm.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  textfileDir = config.services.textfileMetrics.directory;
  prefix = config.services.textfileMetrics.metricPrefix;
  cfg = config.services.gitDeploy.autoUpgrade;
  hold = config.services.gitDeploy.hold;

  # The unit nixos-rebuild runs switch-to-configuration in, for every
  # switch: a deploy's, try-confirm's and this upgrade's own.
  switchUnit = "nixos-rebuild-switch-to-configuration.service";

  # Runs as the first ExecCondition, see the note at the unit below.
  waitForSwitch = pkgs.writeShellScript "auto-upgrade-wait-for-switch" ''
    deadline=$(( $(${pkgs.coreutils}/bin/date +%s) + ${toString cfg.switchWaitSec} ))
    said=
    while :; do
      case "$(${config.systemd.package}/bin/systemctl show -P ActiveState ${switchUnit})" in
        activating | active | deactivating | reloading) ;;
        *) exit 0 ;;
      esac
      if [ -z "$said" ]; then
        echo "${switchUnit} is running - waiting for that switch to finish"
        said=1
      fi
      if [ "$(${pkgs.coreutils}/bin/date +%s)" -ge "$deadline" ]; then
        echo "${switchUnit} still running after ${toString cfg.switchWaitSec}s - skipping this run"
        exit 1
      fi
      ${pkgs.coreutils}/bin/sleep 5
    done
  '';

  # Skips the run while a try-confirm is unconfirmed, see the note at the
  # unit below.
  confirmGuard = pkgs.writeShellScript "auto-upgrade-confirm-guard" ''
    PATH=${config.systemd.package}/bin:$PATH
    ${builtins.readFile ../cli/confirm-guard.sh}
  '';

  # Runs as ExecStopPost, see the note at the unit below.
  resetLock = pkgs.writeShellScript "auto-upgrade-git-reset-lock" ''
    [ "$SERVICE_RESULT" = success ] && exit 0
    cd ${toString cfg.flakeDir} || exit 0
    ${pkgs.git}/bin/git checkout -- flake.lock || true
  '';

  # Runs as ExecStartPost, i.e. only after a successful run. The unit's own
  # failed state is no record of past runs - the next switch clears it - so
  # the time of the last success is kept for an alert on upgrades that have
  # stopped. In the textfile collector's root directory: the upgrade is a
  # root job anyway.
  markSuccess = pkgs.writeShellScript "auto-upgrade-git-mark-success" ''
    set -eu
    out=${textfileDir}/nixos-upgrade.prom
    {
      echo "# HELP ${prefix}nixos_upgrade_last_success_timestamp_seconds Unix time of the last successful nixos-upgrade run."
      echo "# TYPE ${prefix}nixos_upgrade_last_success_timestamp_seconds gauge"
      echo "${prefix}nixos_upgrade_last_success_timestamp_seconds $(${pkgs.coreutils}/bin/date +%s)"
    } > "$out.tmp"
    ${pkgs.coreutils}/bin/chmod 0644 "$out.tmp"
    ${pkgs.coreutils}/bin/mv "$out.tmp" "$out"
  '';
in
{
  options.services.gitDeploy.autoUpgrade = {
    enable = lib.mkEnableOption "nightly auto-upgrade of the flake checkout";

    flakeDir = lib.mkOption {
      type = lib.types.path;
      default = /etc/nixos;
      description = "Directory containing the flake (and its git checkout) to upgrade from.";
    };

    flakeAttr = lib.mkOption {
      type = lib.types.str;
      default = config.networking.hostName;
      defaultText = lib.literalExpression "config.networking.hostName";
      description = "nixosConfigurations attribute name to build, i.e. the `#<attr>` part of the flake ref.";
    };

    updateInputs = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "nixpkgs" ];
      description = "Flake inputs to update before rebuilding. Empty list skips the update step entirely.";
    };

    pull = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Fast-forward the checkout (`git pull --ff-only`) before updating and
        rebuilding. With `updateInputs = [ ]` this makes the host follow a
        flake.lock that is updated - and ideally prebuilt - elsewhere.
      '';
    };

    verifySignatures = {
      enable = lib.mkEnableOption ''
        signature checks before `pull` merges anything: the upstream commit
        must be SSH-signed by `trustedSigners`, or be a lock-only commit by
        `lockOnlySigners` on top of such a commit (rules in
        pkgs/auto-upgrade-git-pull.nix). Anything else fails the run before
        the rebuild, and the host stays on what it runs'';

      trustedSigners = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        default = { };
        example = {
          alice = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI...";
        };
        description = ''
          Signer name to SSH public key. A commit signed by one of these is
          accepted together with all history below it.
        '';
      };

      lockOnlySigners = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        default = { };
        example = {
          builder = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI...";
        };
        description = ''
          Signer name to SSH public key, for a machine that commits the
          updated flake.lock. Accepted only for a single-parent commit that
          changes flake.lock and nothing else, on top of an accepted commit,
          and within flake.lock only moves the pins of `lockOnlyInputs`.
        '';
      };

      lockOnlyInputs = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [ "nixpkgs" ];
        description = ''
          The flake's own inputs a `lockOnlySigners` commit may move; needed
          with any such signer. In their nodes of flake.lock only `rev`,
          `narHash`, `lastModified` and `revCount` may change; where an input
          points, the other nodes and the edges between nodes must stay.
          The build host's `services.gitDeploy.prebuild` needs every input it
          updates here, and so does each host that pulls its lock.
        '';
      };

      package = lib.mkOption {
        type = lib.types.package;
        readOnly = true;
        default = pkgs.callPackage ../pkgs/auto-upgrade-git-pull.nix { } {
          inherit (cfg.verifySignatures) trustedSigners lockOnlySigners lockOnlyInputs;
        };
        defaultText = lib.literalMD "`auto-upgrade-git-pull` for the signers above";
        description = ''
          The verifying pull (`auto-upgrade-git-pull <dir>`, or `--verify
          <rev>`), for other units that pull the same checkout.
        '';
      };
    };

    dates = lib.mkOption {
      type = lib.types.str;
      default = "04:00";
      description = "systemd calendar expression for when to run, passed through to system.autoUpgrade.dates.";
    };

    allowReboot = lib.mkOption {
      type = lib.types.bool;
      # true by default: this module assumes hosts using it have an
      # out-of-band emergency access path (e.g. VNC/console) that makes an
      # automatic reboot safe. Set to false per-host if that's not the case.
      default = true;
      description = "Whether to allow automatic reboots after a kernel/boot-relevant upgrade.";
    };

    rebootWindow = lib.mkOption {
      type = lib.types.nullOr (
        lib.types.submodule {
          options = {
            lower = lib.mkOption {
              type = lib.types.str;
              description = "Lower bound (HH:MM) of the allowed reboot window.";
            };
            upper = lib.mkOption {
              type = lib.types.str;
              description = "Upper bound (HH:MM) of the allowed reboot window.";
            };
          };
        }
      );
      default = null;
      description = "Restrict automatic reboots to this time window. Null means no restriction beyond `dates`.";
    };

    switchWaitSec = lib.mkOption {
      type = lib.types.ints.positive;
      default = 1800;
      description = ''
        How long a run waits, before anything else, for a switch that is
        already running (another `nixos-rebuild switch`, a deploy) to
        finish. A run still waiting after this time is skipped, not failed.
      '';
    };

    rebootDueCommand = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "planned-reboot-due";
      description = ''
        Command asked after a successful switch whether to reboot anyway,
        without a new kernel or initrd: exit 0 reboots, anything else does
        not. It decides about day and time itself. Needs `allowReboot`.
      '';
    };

    deployKeyFile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "/run/secrets/git_deploy_key";
      description = ''
        SSH private key for fetching the flake's git repo, readable by root.
        Read-only access is enough: this module never pushes. Null leaves
        the choice of key to ssh's own configuration.
      '';
    };

    gitAuthorEmail = lib.mkOption {
      type = lib.types.str;
      default = "${config.networking.hostName}@${
        if config.networking.domain != null then config.networking.domain else "localhost"
      }";
      defaultText = lib.literalExpression ''"''${config.networking.hostName}@''${config.networking.domain or "localhost"}"'';
      description = "Email used for the git author/committer identity of git operations run by the unit.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.verifySignatures.enable -> cfg.pull;
        message = "services.gitDeploy.autoUpgrade.verifySignatures needs pull = true - there is nothing to verify otherwise.";
      }
      {
        # A verified checkout must build exactly the signed lock; updating
        # inputs on top of it would build something no signer has seen.
        assertion = cfg.verifySignatures.enable -> cfg.updateInputs == [ ];
        message = "services.gitDeploy.autoUpgrade.verifySignatures needs updateInputs = [ ]: the host would build a lock no signer has seen.";
      }
    ];

    # The verifying pull for interactive use and the allowed-signers file it
    # checks against, to read or test by hand:
    #   git -c gpg.ssh.allowedSignersFile=/etc/auto-upgrade-git/allowed-signers log --show-signature -1
    environment.systemPackages = lib.mkIf cfg.verifySignatures.enable [ cfg.verifySignatures.package ];
    environment.etc."auto-upgrade-git/allowed-signers" = lib.mkIf cfg.verifySignatures.enable {
      source = cfg.verifySignatures.package.allowedSigners;
    };

    # Seed the success marker (markSuccess above) on the first activation
    # with this module, so an alert has a value to age from instead of
    # nothing at all. A switch is as good a starting point as any: the host
    # has just been brought up to date.
    system.activationScripts.nixos-upgrade-marker = ''
      d=${textfileDir}
      if [ -d "$d" ] && [ ! -e "$d/nixos-upgrade.prom" ]; then
        ${markSuccess}
      fi
    '';

    system.autoUpgrade = {
      enable = true;
      flake = "${toString cfg.flakeDir}#${cfg.flakeAttr}";
      # Deliberately no --update-input here; see preStart on the unit below
      # for why the inputs are updated as an explicit step instead.
      flags = [ "-L" ];
      dates = cfg.dates;
      randomizedDelaySec = "45min";
      # A delay derived from the machine ID and the unit name rather than
      # drawn anew. systemd draws it whenever it arms the timer again: on
      # every daemon-reload and during a switch's activation. The base is
      # the last trigger, so inside the window "today's slot + a new delay"
      # can already lie in the past, and the timer fires at once: a deploy at 04:09 started the upgrade in the middle
      # of its own switch (tioan/nixlab#1215). With a fixed delay a reload
      # computes the same time again; before it the timer waits, after it
      # the timer has already run today.
      fixedRandomDelay = true;
      persistent = true;
      allowReboot = cfg.allowReboot;
      rebootWindow = cfg.rebootWindow;
    };

    # After system.autoUpgrade's own script, so only a run that got through
    # asks. With a new kernel or initrd that script has already scheduled
    # the reboot, or left it for the next window - nothing to add then.
    systemd.services.nixos-upgrade.script = lib.mkIf (cfg.allowReboot && cfg.rebootDueCommand != null) (
      lib.mkAfter ''
        booted="$(${pkgs.coreutils}/bin/readlink /run/booted-system/{initrd,kernel,kernel-modules})"
        built="$(${pkgs.coreutils}/bin/readlink /nix/var/nix/profiles/system/{initrd,kernel,kernel-modules})"
        if [ "$booted" = "$built" ] && ${cfg.rebootDueCommand}; then
          ${config.systemd.package}/bin/shutdown -r +1
        fi
      ''
    );

    systemd.services.nixos-upgrade = {
      # git/ssh need to be resolvable as bare commands both in preStart and
      # inside GIT_SSH_COMMAND.
      path = [
        pkgs.git
        pkgs.openssh
      ];

      # A failed run leaves the tree dirty, and that breaks the *next* pull.
      # system.autoUpgrade's script runs `nix flake update` and then the
      # rebuild under `set -e`, so when the rebuild fails the updated
      # flake.lock stays behind as an uncommitted modification in the
      # checkout, and a later `git pull` refuses to fast-forward over it -
      # with the symptom (deploys stop working) far away from the cause (a
      # nightly upgrade nobody watched fail).
      #
      # Discard the lock on any non-success result. Nothing is lost: that
      # lock was never built or activated, and the next run updates it again.
      serviceConfig.ExecStopPost = [ "${resetLock}" ];
      serviceConfig.ExecStartPost = [ "${markSuccess}" ];

      # ExecStopPost is bounded by TimeoutStopSec, 90s by default - and it
      # runs while a timed-out build is still in this cgroup, dying slowly
      # and holding the unit's memory, CPU and IO limits. A thrashing build
      # that ran into TimeoutStartSec once made the `git checkout` in
      # resetLock take longer than those 90s, and it was killed with it,
      # leaving flake.lock modified. Ten minutes is plenty for one file; the
      # reset at the start of the run (preStart below) catches whatever still
      # slips through.
      serviceConfig.TimeoutStopSec = "10min";

      # A hold (modules/hold.nix) means a topic branch is being tried on this
      # host; rebuilding the checkout would silently switch it back.
      # ExecCondition, not an early `exit 0` in the script: exit 1 there ends
      # the unit as skipped - not failed, and before preStart's input update.
      # `nixos-hold merged` also lifts a hold whose branch has been merged
      # and pulled into the checkout meanwhile. The running system's
      # nixos-hold, by its profile path.
      #
      # Before that, wait for a switch that is already running: this run's
      # own switch would fail on the transient unit nixos-rebuild uses for
      # every switch ("…switch-to-configuration.service was already
      # loaded"), and the switch that runs reports the failed upgrade as its
      # own failure (status 4). First, so that a hold set by that switch's
      # deploy (`try`) is seen by the check after it.
      #
      # An unconfirmed try-confirm has no hold yet: without the guard the run
      # would switch the generation under test away while its rollback stays
      # armed (cli/confirm-guard.sh).
      serviceConfig.ExecCondition = [
        "${waitForSwitch}"
        "${confirmGuard}"
      ]
      ++ lib.optional hold.enable (
        pkgs.writeShellScript "auto-upgrade-git-hold" "/run/current-system/sw/bin/nixos-hold merged ${toString cfg.flakeDir}"
      );

      # Update the flake inputs before system.autoUpgrade's own script builds
      # and switches. Not `--update-input <input>` in `flags`: nix warns that
      # it is "a deprecated alias for 'flake update'", and because that flag
      # reaches nix through the rebuild itself, the release that drops it
      # would break the nightly on every host on the same night. Doing the
      # update as its own step removes that failure mode, and says plainly
      # what it does.
      #
      # `cd` rather than `--flake`: passing input names positionally predates
      # the `--flake` option, so this form works across more nix versions.
      #
      # preStart, not `script = lib.mkBefore ...`: the mkAfter block above
      # may already define `script`. ExecStartPre fails the unit the same
      # way, so a broken update stops short of the rebuild and ExecStopPost
      # above puts flake.lock back.
      #
      # Before anything else, put flake.lock back to HEAD: a lock left behind
      # by a run that was killed too hard for ExecStopPost (power loss, a hard
      # reset, resetLock's own timeout) must not be built tonight or block the
      # pull below. Then, with `pull`, fast-forward to what was pushed
      # elsewhere - typically the lock another host updated and prebuilt.
      # With verifySignatures only to a commit that passes the check; a
      # refusal fails the run here, before anything is built or switched.
      preStart = ''
        cd ${toString cfg.flakeDir}
        git checkout -- flake.lock
      ''
      + lib.optionalString cfg.pull (
        if cfg.verifySignatures.enable then
          "${lib.getExe cfg.verifySignatures.package} .\n"
        else
          "git pull --ff-only\n"
      )
      + lib.optionalString (cfg.updateInputs != [ ]) ''
        ${config.nix.package}/bin/nix flake update ${lib.escapeShellArgs cfg.updateInputs}
      '';

      # `environment` (an attrset), not `serviceConfig.Environment` (a list
      # of raw strings): systemd's Environment= line splits unquoted values
      # on whitespace, so values containing spaces (the "<host>
      # auto-upgrade" names, GIT_SSH_COMMAND with its `-o` flags) would be
      # cut at the first space. `environment` is quoted correctly by the
      # NixOS systemd module.
      environment = {
        GIT_AUTHOR_NAME = "${cfg.flakeAttr} auto-upgrade";
        GIT_AUTHOR_EMAIL = cfg.gitAuthorEmail;
        GIT_COMMITTER_NAME = "${cfg.flakeAttr} auto-upgrade";
        GIT_COMMITTER_EMAIL = cfg.gitAuthorEmail;
        # git fetch/merge end with `maintenance run --auto` (repack,
        # multi-pack-index), which detaches into the background by default.
        # The detached children stay in this unit's cgroup and are still
        # running when ExecStart begins, so systemd logs "Found left-over
        # process (git) in control group ... unclean termination of a
        # previous run" on nearly every night that pulled something.
        # Harmless, but it buries real warnings. Running maintenance in the
        # foreground makes preStart wait for it, a second or two.
        GIT_CONFIG_COUNT = "2";
        GIT_CONFIG_KEY_0 = "gc.autoDetach";
        GIT_CONFIG_VALUE_0 = "false";
        GIT_CONFIG_KEY_1 = "maintenance.autoDetach";
        GIT_CONFIG_VALUE_1 = "false";
        GIT_SSH_COMMAND =
          "ssh "
          + lib.optionalString (cfg.deployKeyFile != null) "-i ${cfg.deployKeyFile} -o IdentitiesOnly=yes "
          + "-o StrictHostKeyChecking=yes";
      };
    };
  };
}

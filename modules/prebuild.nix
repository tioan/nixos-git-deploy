# services.gitDeploy.prebuild: the producer side of the verified pull. One
# host owns flake.lock: every night it pulls the checkout (verified, like
# the nightly upgrade), updates the listed inputs, builds every host of the
# flake, optionally runs `nix flake check` as a gate, hands the built
# systems to an upload command (a binary cache), and only then commits the
# lock - signed with a key that the other hosts accept for lock-only
# commits (verifySignatures.lockOnlySigners) - and pushes it. The other
# hosts pull that lock in their own nightly upgrade and substitute what was
# built here instead of building it themselves.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.gitDeploy.prebuild;
  upgrade = config.services.gitDeploy.autoUpgrade;
  fc = cfg.flakeCheck;
  vmUnit = fc.enable && fc.vmTestsAttr != null;

  # The same verifying pull as the hosts' nightly upgrade.
  pullCmd = lib.getExe upgrade.verifySignatures.package;

  inherit (pkgs.stdenv.hostPlatform) system;
  flakeDir = toString cfg.flakeDir;
  inherit (cfg) stateDir;
  textfileDir = config.services.textfileMetrics.directory;
  prefix = config.services.textfileMetrics.metricPrefix;
  writeProm = lib.getExe config.services.textfileMetrics.writeProm;

  # The names of the checks that run after the push instead of before it,
  # as a JSON list, evaluated from the given flake reference.
  vmTestsJson =
    flake:
    if fc.vmTestsAttr == null then "'[]'" else ''"$(nix eval --json "${flake}#${fc.vmTestsAttr}")"'';

  # flake-check-metrics <part> <started> <failed>: one run of the flake
  # check (part "gate": before the push, "vm": after it) into the textfile
  # collector's root directory - both units are root jobs, like
  # nixos-upgrade. Written after every run, passed or failed, so an alert
  # can tell failed checks from checks that stopped running.
  flakeCheckMetrics = pkgs.writeShellScript "flake-check-metrics" ''
    set -eu
    part=$1 started=$2 failed=$3
    now=$(${pkgs.coreutils}/bin/date +%s)
    ${writeProm} ${textfileDir}/flake-check-$part.prom ${pkgs.coreutils}/bin/printf '%s\n' \
      "# HELP ${prefix}flake_check_last_run_timestamp_seconds Unix time the nightly flake check (part: gate before the lock push, vm after it) last finished." \
      "# TYPE ${prefix}flake_check_last_run_timestamp_seconds gauge" \
      "${prefix}flake_check_last_run_timestamp_seconds{part=\"$part\"} $now" \
      "# HELP ${prefix}flake_check_failed_checks Checks that failed in the last nightly flake check run." \
      "# TYPE ${prefix}flake_check_failed_checks gauge" \
      "${prefix}flake_check_failed_checks{part=\"$part\"} $failed" \
      "# HELP ${prefix}flake_check_duration_seconds Duration of the last nightly flake check run." \
      "# TYPE ${prefix}flake_check_duration_seconds gauge" \
      "${prefix}flake_check_duration_seconds{part=\"$part\"} $((now - started))"
  '';

  # Only after a run that got through to the end (built, checked, uploaded,
  # lock pushed or nothing to push). The unit's failed state is no record:
  # the next switch clears it.
  prebuildMetrics = pkgs.writeShellScript "git-deploy-prebuild-metrics" ''
    set -eu
    started=$1
    now=$(${pkgs.coreutils}/bin/date +%s)
    ${writeProm} ${textfileDir}/git-deploy-prebuild.prom ${pkgs.coreutils}/bin/printf '%s\n' \
      "# HELP ${prefix}git_deploy_prebuild_last_success_timestamp_seconds Unix time of the last successful nightly prebuild (lock updated, hosts built, uploaded, pushed)." \
      "# TYPE ${prefix}git_deploy_prebuild_last_success_timestamp_seconds gauge" \
      "${prefix}git_deploy_prebuild_last_success_timestamp_seconds $now" \
      "# HELP ${prefix}git_deploy_prebuild_duration_seconds Duration of the last successful nightly prebuild." \
      "# TYPE ${prefix}git_deploy_prebuild_duration_seconds gauge" \
      "${prefix}git_deploy_prebuild_duration_seconds $((now - started))"
  '';

  # The checks that run after the lock push (vmTestsAttr): tests too slow or
  # too flaky to hold back every host's updates on - so a failure here only
  # reports, the next night tries again. With an empty list it runs nothing
  # and reports 0, so alerts on part "vm" stay valid. From the commit the
  # prebuild just pushed, by rev, so a pull into the checkout meanwhile
  # changes nothing under it.
  vmCheck = pkgs.writeShellScript "git-deploy-flake-check-vm" ''
    set -euo pipefail
    started=$(date +%s)
    flake="git+file://${flakeDir}?rev=$(git -C ${flakeDir} rev-parse HEAD)"
    failed=""
    for t in $(jq -r '.[]' <<<${vmTestsJson "$flake"}); do
      echo "git-deploy-flake-check-vm: $t"
      nix build --no-link -L "$flake#checks.${system}.$t" || failed="$failed $t"
    done
    ${flakeCheckMetrics} vm "$started" "$(wc -w <<<"$failed")"
    if [ -n "$failed" ]; then
      echo "git-deploy-flake-check-vm: failed:$failed" >&2
      exit 1
    fi
  '';

  hostsCmd =
    if cfg.hosts == null then
      "nix eval --json .#nixosConfigurations --apply builtins.attrNames | jq -r '.[]'"
    else
      "printf '%s\\n' ${lib.escapeShellArgs cfg.hosts}";

  # Optional input groups (optionalGroups): after the core inputs are built
  # and checked, each group's inputs are updated and its builds run; a group
  # that fails is taken back out of the lock, the rest goes ahead.
  groupNames = lib.attrNames cfg.optionalGroups;
  # Inputs the run moves that no pull would accept in its lock commit.
  unlisted = lib.subtractLists upgrade.verifySignatures.lockOnlyInputs (
    lib.unique (cfg.updateInputs ++ lib.concatMap (g: g.inputs) (lib.attrValues cfg.optionalGroups))
  );

  # group-metrics <group> <ok>: whether the group's update made it into the
  # last run's lock, and since when it last did - carried over from the
  # previous file on a failure, so an alert can tell "failed tonight" from
  # "failing for a week".
  groupMetrics = pkgs.writeShellScript "git-deploy-prebuild-group-metrics" ''
    set -eu
    group=$1 ok=$2
    file=${textfileDir}/git-deploy-prebuild-group-$group.prom
    now=$(${pkgs.coreutils}/bin/date +%s)
    last=$now
    if [ "$ok" != 1 ]; then
      last=$(${pkgs.gnused}/bin/sed -n 's/^${prefix}git_deploy_prebuild_group_last_success_timestamp_seconds{[^}]*} //p' "$file" 2>/dev/null || true)
    fi
    {
      echo "# HELP ${prefix}git_deploy_prebuild_group_success 1 if the optional input group's update built and went into the last prebuild's lock, 0 if it was reset."
      echo "# TYPE ${prefix}git_deploy_prebuild_group_success gauge"
      echo "${prefix}git_deploy_prebuild_group_success{group=\"$group\"} $ok"
      if [ -n "$last" ]; then
        echo "# HELP ${prefix}git_deploy_prebuild_group_last_success_timestamp_seconds Unix time the optional input group's update last went into the lock."
        echo "# TYPE ${prefix}git_deploy_prebuild_group_last_success_timestamp_seconds gauge"
        echo "${prefix}git_deploy_prebuild_group_last_success_timestamp_seconds{group=\"$group\"} $last"
      fi
    } >"$file.tmp"
    ${writeProm} "$file" ${pkgs.coreutils}/bin/cat "$file.tmp"
    ${pkgs.coreutils}/bin/rm -f "$file.tmp"
  '';

  # One group: update its inputs, build its attributes (in its store if it
  # has one, then copy the outputs here), and keep the new out-links only if
  # all of it went through; else flake.lock goes back to how it was before
  # the group.
  runGroup =
    name: g:
    let
      t = "timeout --kill-after=60 ${toString g.timeout}";
      build =
        attr:
        if g.store == null then
          ''${t} nix build -L --no-link --print-out-paths ".#${attr}"''
        else
          ''${t} nix build -L --no-link --print-out-paths --eval-store auto --store ${lib.escapeShellArg g.store} ".#${attr}"'';
    in
    ''
      echo "git-deploy-prebuild: optional group ${name}"
      cp flake.lock "$groupTmp/lock"
      rm -rf "$groupTmp/links" && mkdir -p "$groupTmp/links"
      ok=1
      ${t} nix flake update ${lib.escapeShellArgs g.inputs} || ok=0
      ${lib.concatImapStrings (i: attr: ''
        if [ "$ok" = 1 ]; then
          if outs=$(${build attr}); then
            ${lib.optionalString (g.store != null) ''
              ${t} nix copy --no-check-sigs --from ${lib.escapeShellArg g.store} $outs || ok=0
            ''}
            n=0
            for o in $outs; do
              n=$((n + 1))
              [ "$ok" = 1 ] && nix build --out-link "$groupTmp/links/${toString i}-$n" "$o" || ok=0
            done
          else
            ok=0
          fi
        fi
      '') g.build}
      if [ "$ok" = 1 ]; then
        # Linked anew, not moved: Nix registers a GC root by the path of its
        # link, so a moved link protects nothing. The old links go only now,
        # and the ones in $groupTmp hold the outputs until the new ones do.
        rm -rf ${stateDir}/groups/${name}
        mkdir -p ${stateDir}/groups/${name}
        for l in "$groupTmp"/links/*; do
          nix build --out-link "${stateDir}/groups/${name}/''${l##*/}" "$(readlink "$l")"
        done
      else
        echo "git-deploy-prebuild: optional group ${name} failed - its inputs stay as they were, the rest goes ahead" >&2
        cp "$groupTmp/lock" flake.lock
      fi
      ${groupMetrics} ${name} "$ok"
    '';

  maxJobsFlag = lib.optionalString (fc.maxJobs != null) "--max-jobs ${toString fc.maxJobs}";

  # Shell functions of the run: many attributes from one evaluation, built
  # in one go, and which of them did not make it. Per attribute, `nix
  # build` would evaluate the flake anew each time - with the updated (so
  # uncommitted) flake.lock without the evaluation cache.
  drvFunctions = ''
    # evalDrvs <attr> <suffix> <file> <name>...: "<name> <drvPath>" lines
    # for <attr>.<name>.<suffix> into <file>, from one evaluation. If that
    # fails, each on its own: a name that does not evaluate is then missing
    # from <file>, for the caller to report.
    evalDrvs() {
      local attr=$1 suffix=$2 file=$3 names n d
      shift 3
      names=$(printf '%s\n' "$@" | jq -Rsc 'split("\n") | map(select(. != ""))')
      if nix eval --json ".#$attr" --apply \
        "s: builtins.listToAttrs (map (n: { name = n; value = (builtins.getAttr n s).$suffix; }) (builtins.fromJSON '''$names'''))" \
        | jq -r 'to_entries[] | "\(.key) \(.value)"' >"$file"; then
        return 0
      fi
      echo "git-deploy-prebuild: evaluating $attr in one go failed - one by one" >&2
      : >"$file"
      for n in "$@"; do
        if d=$(nix eval --raw ".#$attr.\"$n\".$suffix"); then
          echo "$n $d" >>"$file"
        fi
      done
    }

    # drvOf <name> <file>: the derivation evalDrvs found for <name>.
    drvOf() {
      local n d
      while read -r n d; do
        if [ "$n" = "$1" ]; then
          echo "$d"
          return 0
        fi
      done <"$2"
      return 1
    }

    # buildDrvs <file> [flag...]: every derivation in <file>, in one build;
    # one that fails does not stop the others (--keep-going). Which ones
    # made it, builtOutputs tells.
    buildDrvs() {
      local file=$1 n d targets=()
      shift
      while read -r n d; do
        targets+=("$d^*")
      done <"$file"
      [ ''${#targets[@]} -gt 0 ] || return 0
      nix build -L --no-link --keep-going "$@" "''${targets[@]}" || true
    }

    # builtOutputs <drvPath>: its output paths if all of them are in the
    # store, else it fails.
    builtOutputs() {
      local outs
      outs=$(nix-store --query --outputs "$1") || return 1
      # shellcheck disable=SC2086
      nix-store --check-validity $outs 2>/dev/null || return 1
      echo $outs
    }
  '';

  prebuild = pkgs.writeShellScript "git-deploy-prebuild" ''
    set -euo pipefail
    started=$(date +%s)
    cd ${flakeDir}

    # Puts flake.lock back, and the checkout too if a run before this one
    # ended without its stop hook (a reboot between lock commit and push).
    ${resetCheckout}
    # Build and sign only on top of a verified upstream: the lock commit
    # below is signed with a key the hosts accept, and must never end up on
    # a commit they would refuse on its own.
    ${pullCmd} .
    nix flake update ${lib.escapeShellArgs cfg.updateInputs}
    # What this run builds, checks and may push. Anything else pulling into
    # ${flakeDir} meanwhile would leave nothing to commit, or a lock on top
    # of a commit nothing here built - both are caught before the push below.
    builtHead=$(git rev-parse HEAD)
    builtLock=$(sha256sum <flake.lock)

    ${drvFunctions}
    drvTmp=$(mktemp -d)

    # Every host from one evaluation and one build, side by side; a host
    # that does not evaluate or build is named below. The out-links double
    # as GC roots: a nightly GC must not collect tonight's builds before the
    # hosts have fetched them.
    hosts=$(${hostsCmd})
    mkdir -p ${stateDir}/systems
    echo "git-deploy-prebuild: building$(printf ' %s' $hosts)"
    evalDrvs nixosConfigurations config.system.build.toplevel.drvPath "$drvTmp/hosts" $hosts
    buildDrvs "$drvTmp/hosts"
    failed=""
    for h in $hosts; do
      if d=$(drvOf "$h" "$drvTmp/hosts") && outs=$(builtOutputs "$d"); then
        nix build --out-link ${stateDir}/systems/$h $outs
      else
        failed="$failed $h"
      fi
    done
    # One host that does not build holds the lock back for all of them: they
    # would only try to build the same failure themselves, from source.
    if [ -n "$failed" ]; then
      echo "git-deploy-prebuild: failed to build:$failed - flake.lock not pushed" >&2
      exit 1
    fi
    # The link of a host no longer built (gone from the flake, or left out
    # of `hosts`) would be uploaded every night and stay a GC root for good.
    built=" $(tr '\n' ' ' <<<"$hosts") "
    for l in ${stateDir}/systems/*; do
      case "$built" in
        *" ''${l##*/} "*) ;;
        *) rm -f "$l" ;;
      esac
    done
    ${lib.optionalString fc.enable ''

      # Every check of the flake on the new lock, except the ones that run
      # after the push (vmTestsAttr): a failure means the new lock breaks
      # something, and it holds the lock back like a host build. First every
      # output evaluated (`nix flake check` without building; a failure
      # there counts as the one check "flake-outputs"), then the checks,
      # built in one go (at most flakeCheck.maxJobs at once); a check that
      # failed there is built once more, alone - which gives a VM test that
      # failed on timing under load a second run.
      #
      # All checks are instantiated before that, the ones after the push
      # included: `nix flake check --no-build` writes nothing to the store,
      # so a check that needs a path of its own evaluation there (a .drv
      # file's closure, a copied source) fails with "path ... is not valid"
      # on every lock whose paths are new.
      checkStarted=$(date +%s)
      checkFailed=""
      allChecks=$(nix eval --json .#checks.${system} --apply builtins.attrNames | jq -r '.[]')
      : >"$drvTmp/all-checks"
      if [ -n "$allChecks" ]; then
        evalDrvs checks.${system} drvPath "$drvTmp/all-checks" $allChecks
      fi
      nix flake check --no-build || checkFailed=" flake-outputs"
      gate=$(nix eval --json .#checks.${system} --apply builtins.attrNames \
        | jq -r --argjson vm ${vmTestsJson "."} '.[] | select(. as $n | $vm | index($n) | not)')
      if [ -n "$gate" ]; then
        for c in $gate; do
          if d=$(drvOf "$c" "$drvTmp/all-checks"); then
            echo "$c $d"
          fi
        done >"$drvTmp/checks"
        buildDrvs "$drvTmp/checks" ${maxJobsFlag}
        for c in $gate; do
          if ! d=$(drvOf "$c" "$drvTmp/checks"); then
            checkFailed="$checkFailed $c"
          elif ! builtOutputs "$d" >/dev/null; then
            echo "git-deploy-prebuild: check $c failed, once more alone"
            nix build --no-link "$d^*" || checkFailed="$checkFailed $c"
          fi
        done
      fi
      ${flakeCheckMetrics} gate "$checkStarted" "$(wc -w <<<"$checkFailed")"
      if [ -n "$checkFailed" ]; then
        echo "git-deploy-prebuild: checks failed:$checkFailed - flake.lock not pushed" >&2
        exit 1
      fi
    ''}
    ${lib.optionalString (groupNames != [ ]) ''

      # The optional groups, one after the other on top of the core lock.
      # Not covered by the gate above: their own builds are their check.
      groupTmp=$(mktemp -d)
      ${lib.concatStrings (lib.mapAttrsToList runGroup cfg.optionalGroups)}
      rm -rf "$groupTmp"
      # A group no longer configured keeps no GC roots.
      for d in ${stateDir}/groups/*; do
        [ -e "$d" ] || continue
        case " ${toString groupNames} " in
          *" ''${d##*/} "*) ;;
          *) rm -rf "$d" ;;
        esac
      done
      builtLock=$(sha256sum <flake.lock)
    ''}
    ${lib.optionalString (cfg.uploadCommand != null) ''

      # Before the push: a host that pulls the new lock finds the cache
      # already filled. The optional groups' outputs too, from tonight or,
      # for a group that failed, from the last night it built. An output gone
      # from the store is left out: one dead link would fail the upload, and
      # an optional group must not hold the rest back.
      groupLinks=()
      for l in ${stateDir}/groups/*/*; do
        [ -L "$l" ] || continue
        if [ -e "$l" ]; then
          groupLinks+=("$l")
        else
          echo "git-deploy-prebuild: $l is gone from the store - not uploaded" >&2
          rm -f "$l"
        fi
      done
      ${cfg.uploadCommand} ${stateDir}/systems/* "''${groupLinks[@]}"
    ''}

    # A pull or reset in ${flakeDir} during the run would otherwise end it
    # as a success with nothing pushed. Fail instead, so the unit and its
    # metric say so; the upload above still serves the hosts' builds.
    if [ "$(git rev-parse HEAD)" != "$builtHead" ] || [ "$(sha256sum <flake.lock)" != "$builtLock" ]; then
      echo "git-deploy-prebuild: ${flakeDir} changed during the run (HEAD or flake.lock) - flake.lock not pushed" >&2
      exit 1
    fi

    # Signed (commit.gpgsign in the unit's environment; the rebase re-signs
    # too) - and the rebase goes only onto an upstream that passed the
    # check, never a plain `git pull --rebase`.
    if ! git diff --quiet -- flake.lock; then
      # Until the push went through, the stop hook (resetCheckout) takes a
      # failed or killed run back to the verified HEAD it built on: a lock
      # commit left ahead of upstream would make every later fast-forward
      # pull here fail - the next prebuild's and this host's own upgrade -
      # once upstream moves.
      echo "$builtHead" > ${unpushed}
      git add flake.lock
      git commit -m "flake.lock: nightly update, prebuilt on ${config.networking.hostName} ($(date -u +%Y-%m-%dT%H:%M:%SZ))"
      if git push; then
        :
      elif git fetch --quiet && up=$(git rev-parse '@{upstream}') && ${pullCmd} --verify "$up" \
        && git rebase -X theirs "$up" && git push; then
        echo "git-deploy-prebuild: pushed after rebasing onto upstream"
      else
        echo "git-deploy-prebuild: could not push flake.lock" >&2
        exit 1
      fi
      rm ${unpushed}
    fi

    ${prebuildMetrics} "$started"
    ${lib.optionalString vmUnit ''
      # Queued behind this unit (After=), so it starts once this one exits.
      systemctl start --no-block git-deploy-flake-check-vm.service
    ''}
  '';

  # Like the nightly upgrade: a failed run must not leave flake.lock
  # modified, nor a lock commit it could not push (marked by `unpushed`,
  # holding the verified HEAD the run built on), or the next pull in the
  # checkout refuses. A rebase still in progress (the run was killed in it)
  # is aborted first. `reset --keep`, not `--hard`: it refuses rather than
  # discard someone's uncommitted edits in the checkout. Runs as the stop
  # hook and at the start of every run; a reset that fails keeps the mark,
  # and fails the next run before it builds on that checkout.
  unpushed = "${stateDir}/unpushed";
  resetCheckout = pkgs.writeShellScript "git-deploy-prebuild-reset" ''
    [ "$SERVICE_RESULT" = success ] && exit 0
    cd ${flakeDir} || exit 1
    git=${pkgs.git}/bin/git
    for d in rebase-merge rebase-apply; do
      if [ -d "$($git rev-parse --git-path $d)" ]; then
        $git rebase --abort
        break
      fi
    done
    if [ -e ${unpushed} ]; then
      base=$(${pkgs.coreutils}/bin/cat ${unpushed})
      if [ "$($git rev-parse HEAD)" != "$base" ]; then
        echo "git-deploy-prebuild: flake.lock not pushed - resetting ${flakeDir} to $base"
        $git reset --quiet --keep "$base" || {
          echo "git-deploy-prebuild: could not reset ${flakeDir} to $base" >&2
          exit 1
        }
      fi
      ${pkgs.coreutils}/bin/rm ${unpushed}
    fi
    $git checkout -- flake.lock
  '';
in
{
  options.services.gitDeploy.prebuild = {
    enable = lib.mkEnableOption ''
      the nightly flake.lock owner: verified pull, update of `updateInputs`,
      build of every host, optional flake check and upload, then a signed
      lock commit and push. Needs services.gitDeploy.autoUpgrade.verifySignatures,
      whose pull it uses'';

    flakeDir = lib.mkOption {
      type = lib.types.path;
      default = upgrade.flakeDir;
      defaultText = lib.literalExpression "config.services.gitDeploy.autoUpgrade.flakeDir";
      description = "The git checkout of the flake whose lock this host owns.";
    };

    updateInputs = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "nixpkgs" ];
      description = "Flake inputs the nightly run updates.";
    };

    hosts = lib.mkOption {
      type = lib.types.nullOr (lib.types.listOf lib.types.str);
      default = null;
      example = [
        "web1"
        "db1"
      ];
      description = ''
        nixosConfigurations to build. null: every one the flake has, so a
        new host is covered without an edit here.
      '';
    };

    optionalGroups = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            inputs = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              example = [
                "nixpkgs-darwin"
                "nix-darwin"
              ];
              description = "Flake inputs of the group, updated after the core inputs.";
            };
            build = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              example = [ "darwinConfigurations.mac.system" ];
              description = "Flake attributes that must build for the group's update to go into the lock.";
            };
            store = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              example = "ssh-ng://builder@mac?ssh-key=/run/secrets/builder_key";
              description = ''
                Store to build in, with `--eval-store auto`: evaluated here,
                built there (e.g. a machine of another platform; its user
                need not be trusted), then copied here, where the upload
                finds them. null: built here.
              '';
            };
            timeout = lib.mkOption {
              type = lib.types.ints.positive;
              default = 3600;
              description = "Seconds each step of the group (update, build, copy) may take; a builder that does not answer fails the group, not the run.";
            };
          };
        }
      );
      default = { };
      description = ''
        Input groups that may fall behind without holding back the rest:
        after the core inputs (`updateInputs`) are built and checked, each
        group's inputs are updated and its `build` attributes built. A group
        that fails - a build, or a builder that does not answer - is reset
        in the lock and the run goes on with the rest. Its outputs are kept
        as GC roots under `stateDir`/groups/<name> and handed to the upload
        command. Metrics: `<prefix>git_deploy_prebuild_group_success{group}`
        and `_group_last_success_timestamp_seconds{group}`.
      '';
    };

    dates = lib.mkOption {
      type = lib.types.str;
      default = "02:30";
      description = ''
        systemd calendar expression for when to run. Early enough to be done
        before the hosts' nightly upgrade (services.gitDeploy.autoUpgrade.dates,
        04:00 plus up to 45 minutes by default); a host that starts before
        the new lock is pushed just pulls nothing new tonight.
      '';
    };

    timeout = lib.mkOption {
      type = lib.types.str;
      default = "90min";
      description = "TimeoutStartSec of the run: update, builds, checks and upload together.";
    };

    flakeCheck = {
      enable = lib.mkEnableOption ''
        `nix flake check` on every nightly lock: all checks but the ones
        named by vmTestsAttr after the host builds, holding the lock back
        when one fails; those after the push, in git-deploy-flake-check-vm,
        only reporting'';

      vmTestsAttr = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "lib.vmTestsAfterPush";
        description = ''
          Flake attribute that evaluates to a list of check names (of this
          system) to run after the lock push instead of before it: long or
          timing-sensitive tests that should not hold every host's updates
          back. null: every check runs before the push, and there is no
          git-deploy-flake-check-vm unit.
        '';
      };

      maxJobs = lib.mkOption {
        type = lib.types.nullOr lib.types.ints.positive;
        default = null;
        example = 4;
        description = ''
          How many derivations the checks before the push build at once
          (`--max-jobs`). NixOS VM tests take a guest's memory each and
          time their steps: with the daemon's max-jobs on a large builder,
          dozens of guests at once can push it into swap and timing tests
          over their limits. A check that failed is built once more, alone,
          either way. null: the nix daemon's max-jobs.
        '';
      };
    };

    uploadCommand = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = lib.literalExpression ''"''${pkgs.nix}/bin/nix copy --to s3://cache?region=eu-1"'';
      description = ''
        Command run after the builds and checks, before the push, with the
        built system toplevels (out-links under `stateDir`/systems) appended
        as arguments: fills a binary cache, so the hosts substitute tonight's
        lock instead of building it. A failure holds the lock back. Its
        credentials and tools go into the unit as usual, e.g.
        `systemd.services.git-deploy-prebuild.serviceConfig.EnvironmentFile`
        and `.path`. null: nothing is uploaded.
      '';
    };

    signingKeyFile = lib.mkOption {
      type = lib.types.str;
      example = "/run/secrets/git_signing_key";
      description = ''
        SSH private key the lock commit is signed with, readable by root. Its
        public half belongs in the hosts'
        services.gitDeploy.autoUpgrade.verifySignatures.lockOnlySigners.
      '';
    };

    sshKeyFile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = upgrade.deployKeyFile;
      defaultText = lib.literalExpression "config.services.gitDeploy.autoUpgrade.deployKeyFile";
      description = ''
        SSH private key for fetching from and pushing to the flake's git
        repo; it needs write access. Null leaves the choice of key to ssh's
        own configuration.
      '';
    };

    gitAuthorName = lib.mkOption {
      type = lib.types.str;
      default = "${config.networking.hostName} git-deploy-prebuild";
      defaultText = lib.literalExpression ''"''${config.networking.hostName} git-deploy-prebuild"'';
      description = "Author and committer name of the lock commit.";
    };

    gitAuthorEmail = lib.mkOption {
      type = lib.types.str;
      default = upgrade.gitAuthorEmail;
      defaultText = lib.literalExpression "config.services.gitDeploy.autoUpgrade.gitAuthorEmail";
      description = "Author and committer email of the lock commit.";
    };

    stateDir = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      default = "/var/lib/git-deploy-prebuild";
      description = ''
        State directory of the run. `systems/` holds the out-links of the
        last built hosts (GC roots until the next run); an upload command
        may keep its own state next to it.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = lib.all (n: builtins.match "[A-Za-z0-9_-]+" n != null) groupNames;
        message = "services.gitDeploy.prebuild.optionalGroups: names must be [A-Za-z0-9_-]+ (directories and metric labels).";
      }
      {
        assertion = upgrade.verifySignatures.enable;
        message = "services.gitDeploy.prebuild needs services.gitDeploy.autoUpgrade.verifySignatures: it pulls and rebases only onto verified commits.";
      }
      {
        assertion = upgrade.verifySignatures.lockOnlySigners == { } || unlisted == [ ];
        message = "services.gitDeploy.prebuild updates inputs that the hosts would refuse in a lock-only commit: add ${lib.concatStringsSep ", " unlisted} to services.gitDeploy.autoUpgrade.verifySignatures.lockOnlyInputs.";
      }
    ];

    systemd.services.git-deploy-prebuild = {
      description = "Update flake.lock, build every host and push the lock";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      restartIfChanged = false;
      path = [
        config.nix.package
        pkgs.git
        pkgs.openssh
        pkgs.jq
        config.systemd.package
      ];
      environment = {
        GIT_AUTHOR_NAME = cfg.gitAuthorName;
        GIT_AUTHOR_EMAIL = cfg.gitAuthorEmail;
        GIT_COMMITTER_NAME = cfg.gitAuthorName;
        GIT_COMMITTER_EMAIL = cfg.gitAuthorEmail;
        GIT_SSH_COMMAND =
          "ssh "
          + lib.optionalString (cfg.sshKeyFile != null) "-i ${cfg.sshKeyFile} -o IdentitiesOnly=yes "
          + "-o StrictHostKeyChecking=yes";
        # Sign every commit this unit makes (the lock commit and its
        # rebase) - git config from the environment, so the checkout's own
        # config stays untouched.
        GIT_CONFIG_COUNT = "3";
        GIT_CONFIG_KEY_0 = "gpg.format";
        GIT_CONFIG_VALUE_0 = "ssh";
        GIT_CONFIG_KEY_1 = "user.signingkey";
        GIT_CONFIG_VALUE_1 = cfg.signingKeyFile;
        GIT_CONFIG_KEY_2 = "commit.gpgsign";
        GIT_CONFIG_VALUE_2 = "true";
      };
      serviceConfig = {
        Type = "oneshot";
        ExecStopPost = "${resetCheckout}";
        ExecStart = prebuild;
        TimeoutStartSec = cfg.timeout;
        TimeoutStopSec = "10min";
        PrivateTmp = true;
        Nice = 10;
      };
    };

    systemd.timers.git-deploy-prebuild = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.dates;
        Persistent = true;
      };
    };

    systemd.services.git-deploy-flake-check-vm = lib.mkIf vmUnit {
      description = "Run the flake's VM tests on the lock the nightly prebuild pushed";
      # Started by the prebuild; after it also when started by hand.
      after = [ "git-deploy-prebuild.service" ];
      restartIfChanged = false;
      path = [
        config.nix.package
        pkgs.git
        pkgs.jq
        pkgs.coreutils
      ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = vmCheck;
        TimeoutStartSec = "60min";
        PrivateTmp = true;
        Nice = 10;
      };
    };

    # This host's own upgrade pulls what the prebuild pushes. Never both at
    # once - its reset of flake.lock would pull the rug from under the run -
    # and with After= it waits for a run still going, so it switches to
    # tonight's lock rather than yesterday's. The VM tests too: they keep the
    # CPU busy.
    systemd.services.nixos-upgrade.after = lib.mkIf config.system.autoUpgrade.enable (
      [ "git-deploy-prebuild.service" ] ++ lib.optional vmUnit "git-deploy-flake-check-vm.service"
    );

    # The same for the nightly GC: the prebuild keeps its results as
    # out-links under stateDir/systems, but a build still running has no
    # link yet, and its fresh outputs would be swept. The prebuild is
    # Type=oneshot, so its start job stays queued until the script exits,
    # and a start job for nix-gc queued meanwhile waits behind it (After=
    # delays a job while the other unit still has a job, not only inside one
    # transaction). The VM tests' outputs have no GC root either.
    systemd.services.nix-gc.after = lib.mkIf config.nix.gc.automatic (
      [ "git-deploy-prebuild.service" ] ++ lib.optional vmUnit "git-deploy-flake-check-vm.service"
    );
  };
}

# services.gitDeploy.hold: a host runs a topic branch and nothing may switch
# it back to the main line until that branch is merged.
#
# `nixos-git-deploy try` deploys a topic branch and then writes the hold file
# on the host (branch, commit, since, by) with `nixos-hold set`. Everything
# that would otherwise switch the host back honours it:
#
#   - the nightly upgrade (modules/auto-upgrade.nix skips the run)
#   - `nixos-git-deploy try`, `try-confirm` and `hold-check` from another
#     checkout or branch
#   - anything else that asks `nixos-hold get` or `nixos-hold merged` first
#
# The rule is the same everywhere: a hold blocks a deploy unless the held
# commit is contained in what is about to be deployed - then the branch has
# been merged, the hold has done its job and is removed. A rebase merge
# rewrites the commit, so that case needs `nixos-hold clear` (or
# `nixos-git-deploy release`).
#
# Visibility: a node_exporter textfile metric
# (<metricPrefix>deploy_hold_since_timestamp_seconds, one sample while a hold exists)
# and a warning in every interactive login shell on the host.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.gitDeploy.hold;
  prefix = config.services.textfileMetrics.metricPrefix;
  holdFile = cfg.file;

  nixos-hold = pkgs.callPackage ../pkgs/nixos-hold.nix { } { inherit holdFile; };
in
{
  options.services.gitDeploy.hold = {
    enable = lib.mkEnableOption "deploy holds: `nixos-hold`, the hold metric and the login warning";

    file = lib.mkOption {
      type = lib.types.str;
      default = "/etc/nixos-hold";
      description = "Where the hold is kept. Its presence is the hold.";
    };

    commands = {
      try = lib.mkOption {
        type = lib.types.str;
        default = "nixos-git-deploy try";
        example = "just try";
        description = "How a hold is made, as named in the metric's help text.";
      };

      release = lib.mkOption {
        type = lib.types.str;
        default = "nixos-git-deploy release $(hostname)";
        example = "just release $(hostname)";
        description = ''
          How a hold is dropped by hand, as the login warning suggests it
          after 48 hours. Shell syntax, expanded in the login shell.
        '';
      };
    };

    package = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      default = nixos-hold;
      defaultText = lib.literalMD "`nixos-hold` for `file`";
      description = "The `nixos-hold` command for this host's hold file.";
    };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [ nixos-hold ];

    # Interactive shells only, so `ssh host <command>` output stays clean.
    environment.interactiveShellInit = ''
      if [ -e ${holdFile} ]; then
        echo "*** deploy hold: $(${nixos-hold}/bin/nixos-hold status)"
        __since=$(sed -n 's/^since=//p' ${holdFile})
        if [ $(( $(date +%s) - ''${__since:-0} )) -gt 172800 ]; then
          echo "*** older than 48 h - merge the branch, or \`${cfg.commands.release}\`"
        fi
        unset __since
      fi
    '';

    # One sample while a hold exists, none otherwise, so a panel empties
    # itself after a merge. Labels lose quotes and backslashes; git allows a
    # quote in a branch name, the text format does not without escaping.
    services.textfileMetrics.writers.deploy-hold-metrics = {
      description = "Deploy hold for node_exporter's textfile collector";
      file = "deploy-hold.prom";
      path = [ pkgs.gnused ];
      script = ''
        echo "# HELP ${prefix}deploy_hold_since_timestamp_seconds Unix time a topic branch was deployed with ${cfg.commands.try}; absent without a hold."
        echo "# TYPE ${prefix}deploy_hold_since_timestamp_seconds gauge"
        if [ -e ${holdFile} ]; then
          f() { sed -n "s/^$1=//p" ${holdFile} | head -n1 | tr -d '"\\'; }
          echo "${prefix}deploy_hold_since_timestamp_seconds{branch=\"$(f branch)\",commit=\"$(f commit)\"} $(f since)"
        fi
      '';
      timer = {
        OnBootSec = "1min";
        OnUnitActiveSec = "15min";
      };
    };
  };
}

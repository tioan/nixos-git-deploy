# nixos-hold: read and change a host's deploy hold (modules/hold.nix).
#
#   nixos-hold [status]                      human-readable state
#   nixos-hold get                           `branch commit`, nothing without a hold
#   nixos-hold set <branch> <commit> <by>    hold the host on <branch> at <commit>
#   nixos-hold clear                         drop the hold
#   nixos-hold merged <repo>                 exit 0 when nothing holds the host back
#                                            from <repo>'s HEAD (lifting a merged
#                                            hold), 1 otherwise
#
# The hold file holds key=value lines: branch, commit, since (Unix time), by.
{
  writeShellApplication,
  git,
  coreutils,
  gnused,
}:

{
  holdFile ? "/etc/nixos-hold",
}:

writeShellApplication {
  name = "nixos-hold";
  runtimeInputs = [
    git
    coreutils
    gnused
  ];
  text = ''
    hold=${holdFile}
    field() { sed -n "s/^$1=//p" "$hold" | head -n1; }
    # restart, not start: a start while the writer still runs from the
    # previous refresh (set, then merged a moment later) is merged into that
    # run, which may have read the hold file before it changed - the metric
    # then stays stale until the next timer run. A restart job runs again
    # after it.
    refresh() { systemctl restart --no-block deploy-hold-metrics.service 2>/dev/null || true; }

    case "''${1:-status}" in
      status)
        if [ -e "$hold" ]; then
          since=$(field since)
          echo "held by branch $(field branch) at $(field commit)" \
               "since $(date -d "@$since" '+%Y-%m-%d %H:%M') ($(( ($(date +%s) - since) / 3600 )) h), by $(field by)"
        else
          echo "no hold"
        fi
        ;;
      # Machine-readable, for the justfile: prints `branch commit`, nothing
      # without a hold.
      get)
        if [ -e "$hold" ]; then echo "$(field branch) $(field commit)"; fi
        ;;
      set)
        [ $# -eq 4 ] || { echo "usage: nixos-hold set <branch> <commit> <by>" >&2; exit 2; }
        printf 'branch=%s\ncommit=%s\nsince=%s\nby=%s\n' "$2" "$3" "$(date +%s)" "$4" > "$hold.tmp"
        mv "$hold.tmp" "$hold"
        refresh
        ;;
      clear)
        rm -f "$hold"
        refresh
        ;;
      # Exit 0 when nothing holds the host back from <repo>'s HEAD: no hold,
      # or the held commit is in HEAD's history (merged - the hold is then
      # removed). Exit 1 otherwise, which is what systemd's ExecCondition
      # treats as "skip this run" rather than a failure. A held commit the
      # repo does not know at all counts as not merged.
      merged)
        [ $# -eq 2 ] || { echo "usage: nixos-hold merged <repo>" >&2; exit 2; }
        [ -e "$hold" ] || exit 0
        commit=$(field commit)
        if git -C "$2" merge-base --is-ancestor "$commit" HEAD 2>/dev/null; then
          echo "nixos-hold: branch $(field branch) ($commit) is merged, removing the hold"
          rm -f "$hold"
          refresh
          exit 0
        fi
        echo "nixos-hold: held by branch $(field branch) at $commit, not in $2's HEAD - skipping"
        exit 1
        ;;
      *)
        echo "usage: nixos-hold [status|get|set <branch> <commit> <by>|clear|merged <repo>]" >&2
        exit 2
        ;;
    esac
  '';
}

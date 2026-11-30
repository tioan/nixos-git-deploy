# The second safety net of `nixos-git-deploy try-confirm`: while a try is
# open - the rollback timer armed, not yet confirmed - reboot (or switch)
# back early when the host is cut off, instead of waiting out the timer.
#
# "Cut off" means no answer from any target for `cutOffAfter` seconds: the
# mesh peers in `targets` and, with `defaultGateways`, the next hops of the
# default routes as they are before the try (v4 and v6, a link-local next hop
# with its interface, e.g. fe80::1%eth0). One answer from any of them is
# enough to count as reachable, so a single peer that is down, or a gateway
# that does not answer pings, never fires it on its own.
#
# This module only puts the watchdog (`nixos-confirm-watchdog`) into the
# system with its settings baked in; nothing runs it on its own. The arm
# script (cli/try-confirm-arm.sh) runs the one of the *old* generation -
# the one known to work - as a transient unit next to the rollback timer:
#   nixos-confirm-watchdog probe        resolve the targets, print the ones
#                                       that answer now (one per line)
#   nixos-confirm-watchdog watch <a>..  watch those; when cut off, start
#                                       nixos-confirm-rollback.service
#   nixos-confirm-watchdog cutoff       print cutOffAfter
# Transient, like the timer: a switch does not touch it, a reboot ends it.
# Its unit is bound to the timer (BindsTo=), so it goes away with it - on
# confirmation (try-confirm-keep.sh also stops it explicitly), when the timer
# fires, and when the watchdog itself took the way back.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.gitDeploy.tryConfirm.watchdog;

  watchdog = pkgs.writeShellApplication {
    name = "nixos-confirm-watchdog";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gawk
      pkgs.getent
      pkgs.iproute2
      pkgs.iputils
      pkgs.jq
      pkgs.systemd
    ];
    text = ''
      targets=(${lib.escapeShellArgs cfg.targets})
      default_gateways=${if cfg.defaultGateways then "1" else "0"}
      interval=${toString cfg.checkInterval}
      timeout=${toString cfg.pingTimeout}
      cutoff=${toString cfg.cutOffAfter}

      uptime_s() { cut -d. -f1 /proc/uptime; }

      # Every address worth a ping: the targets resolved now (names only
      # while DNS still works, before the try changes anything) and the
      # default routes' next hops.
      candidates() {
        local t
        for t in "''${targets[@]}"; do
          case "$t" in
            *:* | [0-9]*.[0-9]*.[0-9]*.[0-9]*) echo "$t" ;;
            *)
              getent ahosts "$t" | awk '{ print $1 }' | sort -u | grep . \
                || echo "nixos-confirm-watchdog: $t does not resolve - not watched" >&2
              ;;
          esac
        done
        if [ "$default_gateways" = 1 ]; then
          # Multipath routes carry their next hops in "nexthops".
          ip -4 -j route show default | jq -r '.[] | (., .nexthops[]?) | select(.gateway) | .gateway'
          ip -6 -j route show default | jq -r '.[] | (., .nexthops[]?) | select(.gateway)
            | if (.gateway | startswith("fe80:")) then "\(.gateway)%\(.dev)" else .gateway end'
        fi
      }

      answers() { ping -n -q -c 1 -W "$timeout" -- "$1" >/dev/null 2>&1; }

      # True when any of the addresses answers; pings them in parallel, so a
      # round takes `timeout` seconds at most.
      reachable() {
        local t p ok=1 pids=()
        for t in "$@"; do answers "$t" & pids+=("$!"); done
        for p in "''${pids[@]}"; do if wait "$p"; then ok=0; fi; done
        return "$ok"
      }

      probe() {
        candidates | sort -u | while read -r t; do
          if answers "$t"; then
            echo "$t"
          else
            echo "nixos-confirm-watchdog: $t does not answer now - not watched" >&2
          fi
        done
      }

      watch() {
        [ $# -gt 0 ] || { echo "nixos-confirm-watchdog watch: no targets" >&2; exit 2; }
        local now last_ok down=0
        echo "watching $*: the try's way back after ''${cutoff}s without an answer from any of them"
        last_ok=$(uptime_s)
        while :; do
          if reachable "$@"; then
            now=$(uptime_s)
            if [ "$down" = 1 ]; then
              echo "reachable again after $((now - last_ok))s"
              down=0
            fi
            last_ok=$now
          else
            now=$(uptime_s)
            if [ "$down" = 0 ]; then
              echo "<4>no answer from any of $*"
              down=1
            fi
            if [ $((now - last_ok)) -ge "$cutoff" ]; then
              echo "<3>mesh and gateway unreachable for $((now - last_ok))s ($*) - taking the try's way back (nixos-confirm-rollback.service)"
              systemctl start --no-block nixos-confirm-rollback.service
              # As the recipe does on "n". Stopping the timer also stops this
              # unit (BindsTo=), so it comes last.
              systemctl stop --no-block nixos-confirm-rollback.timer
              exit 0
            fi
          fi
          sleep "$interval"
        done
      }

      case "''${1:-}" in
        probe) probe ;;
        watch) shift; watch "$@" ;;
        cutoff) echo "$cutoff" ;;
        *) echo "usage: nixos-confirm-watchdog probe | watch <address>... | cutoff" >&2; exit 2 ;;
      esac
    '';
  };
in
{
  options.services.gitDeploy.tryConfirm.watchdog = {
    enable = lib.mkEnableOption ''
      the watchdog of `nixos-git-deploy try-confirm`: while a try is open, take its way
      back early when none of the targets has answered for `cutOffAfter`
      seconds. Armed only by cli/try-confirm-arm.sh'';

    targets = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [
        "peer-a.mesh.example.org"
        "192.0.2.2"
      ];
      description = ''
        Names or addresses to ping, typically peers on the mesh. Names are
        resolved when the try is armed, before anything changes; afterwards
        only the addresses are pinged, so broken DNS alone does not count
        as cut off. Targets that do not answer when armed are left out.
      '';
    };

    defaultGateways = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Also ping the next hops of the IPv4 and IPv6 default routes as they
        are when the try is armed (an on-link gateway outside the prefix
        and a link-local next hop such as fe80::1 included).
      '';
    };

    checkInterval = lib.mkOption {
      type = lib.types.ints.positive;
      default = 10;
      description = "Seconds between two rounds of pings.";
    };

    pingTimeout = lib.mkOption {
      type = lib.types.ints.positive;
      default = 2;
      description = "Seconds to wait for each ping's answer.";
    };

    cutOffAfter = lib.mkOption {
      type = lib.types.ints.positive;
      default = 180;
      description = ''
        Seconds without an answer from any target after which the try's
        way back starts. The arm script leaves the watchdog out when the
        try's deadline is less than two minutes longer than this.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.targets != [ ] || cfg.defaultGateways;
        message = "services.gitDeploy.tryConfirm.watchdog: no targets and defaultGateways off - nothing to watch";
      }
      {
        assertion = cfg.cutOffAfter > cfg.checkInterval + cfg.pingTimeout;
        message = "services.gitDeploy.tryConfirm.watchdog: cutOffAfter must be longer than one round (checkInterval + pingTimeout)";
      }
    ];
    environment.systemPackages = [ watchdog ];
  };
}

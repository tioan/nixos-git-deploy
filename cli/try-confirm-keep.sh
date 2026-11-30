# Runs on the host, fed over SSH by `nixos-git-deploy try-confirm` and run as
# is by tests/try-confirm.nix once the change is confirmed: disarm the rollback
# timer and its watchdog and make <new> the system profile and boot default.
#   bash -s -- <new system path> < try-confirm-keep.sh
set -euo pipefail
new=$1
current=$(readlink -f /run/current-system)
if [ "$current" != "$new" ]; then
  echo "the host runs $current, not $new - not confirming" >&2
  exit 1
fi
# Confirm only what is still guarded: without the timer, the rollback has
# fired already or the safety net was gone all along.
if ! systemctl is-active --quiet nixos-confirm-rollback.timer; then
  echo "nixos-confirm-rollback.timer is not active - not confirming; check what the host runs" >&2
  exit 1
fi
# The watchdog first (modules/try-confirm-watchdog.nix): stopping the
# timer ends it as well (BindsTo=), but stopped first it cannot fire in
# between. Had it fired already, the rollback service shows it below.
systemctl stop nixos-confirm-watchdog.service 2>/dev/null || true
systemctl stop nixos-confirm-rollback.timer
if systemctl is-active --quiet nixos-confirm-watchdog.service; then
  echo "nixos-confirm-watchdog.service is still active - not confirming" >&2
  exit 1
fi
# The timer may have fired between the check and the stop.
state=$(systemctl show -P ActiveState nixos-confirm-rollback.service)
if [ "$state" != inactive ]; then
  echo "the rollback is already running (nixos-confirm-rollback.service: $state) - not confirming" >&2
  exit 1
fi
# In reboot mode the rollback only queues the reboot and is done at once, so
# an inactive service does not mean it never ran: making <new> the boot
# default now would reboot into it unconfirmed.
if [ "$(systemctl is-system-running 2>/dev/null || true)" = stopping ] \
  || systemctl list-jobs --no-legend 2>/dev/null | grep -qE ' (reboot|poweroff|halt|shutdown)\.target '; then
  echo "the host is shutting down (the rollback reboot has started) - not confirming" >&2
  exit 1
fi
systemctl reset-failed nixos-confirm-activate.service 2>/dev/null || true
nix-env --profile /nix/var/nix/profiles/system --set "$new"
"$new/bin/switch-to-configuration" boot

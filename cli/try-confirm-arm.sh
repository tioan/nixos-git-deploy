# Runs on the host, fed over SSH by `nixos-git-deploy try-confirm` and run as
# is by tests/try-confirm.nix: arm the rollback timer, prove it is armed, then
# activate <new> in a unit of its own.
#   bash -s -- <new system path> <minutes> [switch|reboot] < try-confirm-arm.sh
#
# The way back: "switch" (default) runs the old generation's
# switch-to-configuration test; "reboot" reboots instead, for changes
# where switching back can leave state of both generations behind, such as
# a change of the network stack. The reboot only lands in the old generation
# because the activation below uses `switch-to-configuration test`, which
# leaves the boot default alone - so in reboot mode the boot default must be
# the running generation before anything is armed.
#
# Where the running generation has the watchdog
# (modules/try-confirm-watchdog.nix), it takes the same way back early when
# the host is cut off from the mesh and its default gateway.
set -euo pipefail
new=$1 minutes=$2 rollback=${3:-switch}
old=$(readlink -f /run/current-system)

# Where a reboot would end up: refuse unless it is $old.
boot_default_is_old() {
  local profile entry entries
  # The system profile is what every loader's entry list is built from; its
  # newest generation is the default. A differing profile means a `boot` or
  # `switch` since the running generation was activated.
  profile=$(readlink -f /nix/var/nix/profiles/system)
  if [ "$profile" != "$old" ]; then
    echo "the system profile is $profile, not the running $old" >&2
    return 1
  fi
  # The loader itself, as it would boot next: a one-shot entry or a default
  # set with `bootctl set-default` / `grub-reboot` overrides the profile.
  entries=$(bootctl list --json=short 2>/dev/null || true)
  if [ -n "$entries" ] && [ "$(jq length <<<"$entries" 2>/dev/null || echo 0)" -gt 0 ]; then
    # systemd-boot and lanzaboote (whose ESP holds systemd-boot too):
    # isDefault already accounts for the one-shot and the EFI default
    # variable; type1 entries and lanzaboote's UKIs (type2) both carry the
    # kernel command line in "options" (seen with systemd 260).
    entry=$(jq -r 'map(select(.isDefault)) | .[0].options // empty' <<<"$entries" \
      | grep -o 'init=[^ ]*' | head -n1 || true)
    if [ "$entry" != "init=$old/init" ]; then
      echo "the default boot entry has ${entry:-no init=}, not init=$old/init" >&2
      return 1
    fi
  elif [ -f /boot/grub/grub.cfg ]; then
    # GRUB as nixpkgs' install-grub.pl writes it: default=0 unless
    # boot.loader.grub.default / "saved" is set, a one-time entry in grubenv's
    # next_entry. With default 0 the first init= is the default entry.
    if ! grep -q '^ *set default=0$' /boot/grub/grub.cfg; then
      echo "grub.cfg does not boot entry 0 by default - cannot tell where a reboot lands" >&2
      return 1
    fi
    if [ -f /boot/grub/grubenv ] && grep -q '^next_entry=.' /boot/grub/grubenv; then
      echo "grubenv has a one-time next_entry set" >&2
      return 1
    fi
    entry=$(grep -o 'init=[^ ]*' /boot/grub/grub.cfg | head -n1 || true)
    if [ "$entry" != "init=$old/init" ]; then
      echo "GRUB's first entry has ${entry:-no init=}, not init=$old/init" >&2
      return 1
    fi
  else
    echo "unknown boot loader (neither systemd-boot/lanzaboote nor /boot/grub/grub.cfg)" >&2
    return 1
  fi
}

case "$rollback" in
  switch)
    back="$old/bin/switch-to-configuration test"
    what="Roll back to $old"
    ;;
  reboot)
    if ! boot_default_is_old; then
      echo "a reboot would not land in the running generation - nothing armed, nothing activated" >&2
      exit 1
    fi
    back="/run/current-system/sw/bin/systemctl reboot"
    what="Reboot into $old"
    ;;
  *)
    echo "rollback must be switch or reboot, not $rollback" >&2
    exit 1
    ;;
esac
systemctl reset-failed nixos-confirm-activate.service 2>/dev/null || true
# The rollback waits for an activation that is still running: switching
# back in the middle of it once left a network cut-over in a mix of both
# generations (the activation took 17 min against a 15 min deadline). RemainAfterElapse=no: a fired timer goes away instead of
# staying "active (elapsed)", which would block the next try-confirm and
# look armed to the checks. Absolute paths - a systemd-run unit has no PATH to speak of.
#
# No login session here, unlike the activation below: the way back
# must not depend on PAM. Its exit status is read by nobody; a failed user
# activation of root leaves the system switched back all the same.
systemd-run --quiet --unit=nixos-confirm-rollback --collect \
  --on-active="${minutes}min" --timer-property=AccuracySec=1s \
  --timer-property=RemainAfterElapse=no \
  --description="$what - nixos-git-deploy try-confirm was not confirmed" \
  /run/current-system/sw/bin/bash -c \
  "while /run/current-system/sw/bin/systemctl is-active --quiet nixos-confirm-activate.service; do /run/current-system/sw/bin/sleep 5; done; exec $back"
# Nothing changes before the way back is in place.
if ! systemctl is-active --quiet nixos-confirm-rollback.timer; then
  echo "nixos-confirm-rollback.timer is not active after arming - nothing activated" >&2
  exit 1
fi
# The second net (modules/try-confirm-watchdog.nix): cut off from the
# mesh and the default gateway for a few minutes, the host takes the way
# back above before the timer would. Optional - only where the old
# generation has the watchdog, which is also the one that runs, so it does
# not depend on what the try changes. Bound to the timer: confirming,
# the timer firing or the watchdog firing ends it. Nothing here stops the
# try; without the watchdog the timer still guards it.
watchdog=$old/sw/bin/nixos-confirm-watchdog
watched=""
if [ -x "$watchdog" ]; then
  cutoff=$("$watchdog" cutoff)
  targets=$("$watchdog" probe | paste -sd' ' -) || targets=""
  if [ $((minutes * 60)) -lt $((cutoff + 120)) ]; then
    echo "no watchdog: the try's ${minutes} min are not two minutes longer than its ${cutoff}s cut-off" >&2
  elif [ -z "$targets" ]; then
    echo "no watchdog: none of its targets answers now" >&2
  else
    systemctl reset-failed nixos-confirm-watchdog.service 2>/dev/null || true
    # As hardened as pinging and asking systemd for a unit start allow.
    # shellcheck disable=SC2086 # one argument per target
    if systemd-run --quiet --unit=nixos-confirm-watchdog --collect \
      -p BindsTo=nixos-confirm-rollback.timer -p After=nixos-confirm-rollback.timer \
      -p ProtectSystem=strict -p ProtectHome=yes -p PrivateTmp=yes -p PrivateDevices=yes \
      -p NoNewPrivileges=yes -p CapabilityBoundingSet=CAP_NET_RAW \
      -p RestrictAddressFamilies="AF_UNIX AF_INET AF_INET6 AF_NETLINK" \
      -p ProtectKernelTunables=yes -p ProtectKernelModules=yes -p ProtectKernelLogs=yes \
      -p ProtectControlGroups=yes -p ProtectClock=yes -p ProtectHostname=yes \
      -p RestrictNamespaces=yes -p RestrictRealtime=yes -p RestrictSUIDSGID=yes \
      -p LockPersonality=yes -p MemoryDenyWriteExecute=yes \
      -p SystemCallArchitectures=native -p SystemCallFilter=@system-service \
      --description="Take the way back early when cut off - nixos-git-deploy try-confirm was not confirmed" \
      "$watchdog" watch $targets; then
      watched=" - watchdog on $targets after ${cutoff}s"
    else
      echo "no watchdog: its unit did not start" >&2
    fi
  fi
fi
# The activation holds a root login session of its own: the SSH
# session that ran this script closes right away, and with root's last
# session logind stops root's user manager - in the middle of
# switch-to-configuration reloading root's user units, which then exits 4
# although the system switched. Class "background" keeps the user manager
# up (or starts it) until the activation ends; afterwards it goes as before.
# Should the session not open, nothing is activated and the timer rolls back.
systemd-run --quiet --unit=nixos-confirm-activate --service-type=exec \
  -p PAMName=login -E XDG_SESSION_CLASS=background -E LOCALE_ARCHIVE -E NIXOS_NO_CHECK \
  "$new/bin/switch-to-configuration" test
echo "armed ($rollback): back to $old at $(date -d "+${minutes} min" +%H:%M:%S) unless confirmed$watched"

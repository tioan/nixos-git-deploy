# Runs on the host: exit 1 while a `nixos-git-deploy try-confirm` there is
# unconfirmed (its rollback timer armed) or being rolled back, else 0. A
# switch now would replace the generation under test, and the rollback would
# still fire or collide with it.
#
# The service comes first: a timer that fired stays active while its rollback
# runs, and then "it fires at" would be wrong. The service needs its own look
# because the answer "n" and the watchdog stop the timer while it runs.
#
# Fed over SSH by nixos-git-deploy (switch, try, try-confirm, hold-check) and
# run by the nightly upgrade as its ExecCondition (modules/auto-upgrade.nix),
# where exit 1 skips the run.
if systemctl is-active --quiet nixos-confirm-rollback.service; then
  echo "an unconfirmed try-confirm is being rolled back right now (nixos-confirm-rollback.service). Wait for it to finish, then try again." >&2
  exit 1
fi
if systemctl is-active --quiet nixos-confirm-rollback.timer; then
  echo "a try-confirm is still unconfirmed and its rollback is armed (nixos-confirm-rollback.timer). Answer that try-confirm or wait for the rollback, then try again. It fires at:" >&2
  systemctl list-timers --no-pager nixos-confirm-rollback.timer >&2
  exit 1
fi

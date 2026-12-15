# nixos-git-deploy: try a topic branch on a NixOS host before it is merged,
# from the workstation's checkout. Hosts need modules/hold.nix (nixos-hold);
# try-confirm also uses the watchdog of modules/try-confirm-watchdog.nix where
# the running generation has it.
#
# Prepended by package.nix: try_confirm_arm, try_confirm_keep and
# confirm_guard, the store paths of the scripts fed to the host.

usage() {
  cat <<'EOF'
usage: nixos-git-deploy <command> [arguments]

try, try-confirm, switch and hold-check refuse while an earlier try-confirm
on <target> is unconfirmed or being rolled back.

  try <flake>#<attr> <target> [options]
      Build and switch the current branch on <target>, then hold the host
      there: the nightly upgrade and other deploys leave it alone until the
      branch is merged.
  try-confirm <flake>#<attr> <target> [options] [--minutes N]
              [--rollback switch|reboot] [--via <target>]
      Like try, with a dead-man switch: the host switches (or reboots) back
      unless you confirm within N minutes (default 5) that it is reachable.
  switch <flake>#<attr> <target> [--build-host <host>]
      Build and switch, without any hold logic.
  hold-check <target> [<branch>]
      Exit 1 when a hold on <target> blocks deploying HEAD. Prints "lift"
      when there is a hold that HEAD makes obsolete.
  preflight [--base <ref>]
      The checks of try: on a branch other than the base's, clean tree,
      based on <ref>. Prints the branch.
  release <target>
      Drop the hold on <target> without switching anything back.
  status <target>...
      Show the hold on each target.

options of try and try-confirm:
  --build-host <host>   build there (nixos-rebuild --build-host)
  --base <ref>          the branch must contain <ref> (default origin/main);
                        fetched from its remote first

<target> is what ssh takes, e.g. root@host.example.org.
EOF
}

die() {
  echo "nixos-git-deploy: $*" >&2
  exit 1
}

ssh_t() { ssh -o ConnectTimeout=10 -o ServerAliveInterval=5 -o ServerAliveCountMax=2 "$@"; }

# nixos-rebuild-ng appends its own ControlMaster/ControlPath/ControlPersist
# (a master per run in a temporary directory) after NIX_SSHOPTS, so it never
# reuses a master from the workstation's ssh_config, and a security key asks
# again on every run. Empty, ssh_config decides; a value set by the caller wins.
export NIXOS_REBUILD_SSH_DEFAULT_OPTS="${NIXOS_REBUILD_SSH_DEFAULT_OPTS-}"

# The checks try and try-confirm share; prints the branch.
preflight() {
  local base=$1 branch
  branch=$(git symbolic-ref --short HEAD)
  [ "$branch" != "${base#*/}" ] || die "on ${base#*/} - deploy it the regular way"
  [ -z "$(git status --porcelain)" ] || die "uncommitted changes - commit them first, the hold names a commit"
  case "$base" in
    */*) git fetch -q "${base%%/*}" "${base#*/}" ;;
  esac
  git merge-base --is-ancestor "$base" HEAD || die "$branch is not based on the current $base - rebase it first: git rebase $base"
  echo "$branch"
}

# Refuses while a try-confirm on addr is unconfirmed (confirm-guard.sh): the
# guard names when the rollback fires. A host it cannot ask is an error.
confirm_check() {
  local addr=$1 rc=0
  # shellcheck disable=SC2154 # set by package.nix
  ssh_t "$addr" bash -s <"$confirm_guard" || rc=$?
  case $rc in
    0) ;;
    1) die "refusing to touch $addr" ;;
    *) die "cannot ask $addr for an armed rollback (exit $rc)" ;;
  esac
}

# Exit 1 (with the reason) when a hold on addr blocks deploying this
# checkout's HEAD. Prints `lift` when there is a hold that HEAD makes
# obsolete: its commit is in HEAD's history, or it belongs to `branch`
# (the one try is deploying again). A host it cannot ask is an error, not
# "no hold"; only a host without nixos-hold at all (exit 127: a fresh host
# at its first deploy) counts as unheld. An unconfirmed try-confirm blocks
# like a hold: it has not written one yet.
hold_check() {
  local addr=$1 branch=${2:-} rc=0 out held commit
  confirm_check "$addr"
  out=$(ssh "$addr" nixos-hold get) || rc=$?
  case $rc in
    0) ;;
    127)
      echo "$addr has no nixos-hold (first deploy?) - no hold to honour" >&2
      return 0
      ;;
    *) die "cannot read the hold on $addr (exit $rc)" ;;
  esac
  read -r held commit <<<"$out" || true
  [ -n "${commit:-}" ] || return 0
  if git merge-base --is-ancestor "$commit" HEAD 2>/dev/null || { [ -n "$branch" ] && [ "$held" = "$branch" ]; }; then
    echo lift
    return 0
  fi
  echo "$addr is held by branch $held at $commit, which this checkout does not contain." >&2
  echo "Merge it first, or drop the hold: nixos-git-deploy release $addr" >&2
  exit 1
}

# The build and switch behind try, without any hold logic.
switch() {
  local flake=$1 addr=$2 build_host=$3
  nixos-rebuild switch --flake "$flake" ${build_host:+--build-host "$build_host"} --target-host "$addr" --use-substitutes
}

set_hold() {
  local addr=$1 branch=$2
  ssh_t "$addr" nixos-hold set "$(printf '%q' "$branch")" "$(git rev-parse HEAD)" "$(printf '%q' "$USER@$(hostname -s)")"
}

# Builds and switches like switch, then holds the host there. Run it from
# the topic's worktree. Requires a committed tree (the hold names a commit)
# based on the current base, since anything older would roll back what
# others merged meanwhile. Refuses while another branch holds the host.
try() {
  local flake=$1 addr=$2 build_host=$3 base=$4 branch
  branch=$(preflight "$base")
  hold_check "$addr" "$branch" >/dev/null
  switch "$flake" "$addr" "$build_host"
  set_hold "$addr" "$branch"
  echo "$addr now runs $branch and is held there. After the merge, deploy it from $base."
}

# try with a dead-man switch, for changes that can cut the host off
# (network, mesh, SSH, firewall). On the host, before anything changes, a
# timer is armed that switches back to the running generation after
# `minutes`; then the branch is activated with `switch-to-configuration
# test`, which leaves the boot default alone - a reboot or a hang ends up in
# the old generation as well. Only when this workstation reaches the host
# again and you answer "y" is the timer stopped, the system profile and boot
# entry set, and the hold written as with try. Anything else - no answer,
# no connection - and the host rolls itself back.
#
# Activated by a detached unit on the host, not through nixos-rebuild: its
# `systemd-run --pipe` ties switch-to-configuration to this SSH session,
# and a change that drops the session would kill the activation halfway.
# That unit holds a root login session of its own, so root's user manager
# does not go down mid-activation when the SSH session closes.
#
#   rollback=switch  (default) the timer switches back to the old generation
#   rollback=reboot  the timer reboots instead - for network-stack changes,
#                    where switching back can leave state of both behind. The
#                    host refuses to arm unless its boot default is the
#                    running generation (try-confirm-arm.sh).
#   via              where to deploy to, when the host answers under a
#                    different name afterwards (a rename) - the confirmation
#                    always goes to <target>.
#
# Either mode: where the running generation has it, a watchdog takes the
# same way back early once the host has reached neither its targets nor its
# default gateway for a few minutes (modules/try-confirm-watchdog.nix).
#
# The pattern - apply, check from outside, keep only on confirmation within
# a deadline, otherwise revert - is snowball's (BBBSnowball) firewall-update
# for iptables, here for a whole NixOS generation:
# https://github.com/BBBSnowball/nixcfg/blob/35264a74189686e8ce0231b4752f85225d0c9e00/hosts/sonline0/firewall-update.sh
try_confirm() {
  local flake=$1 addr=$2 build_host=$3 base=$4 minutes=$5 rollback=$6 via=$7
  local branch new deadline state act sys timer answer
  # The answer below is what proves a human reached the host after the
  # change; a piped "y" confirms blind.
  [ -t 0 ] || die "try-confirm needs a terminal to ask for the confirmation - run it in a terminal, not with piped input"
  branch=$(preflight "$base")
  via=${via:-$addr}
  hold_check "$via" "$branch" >/dev/null

  new=$(nixos-rebuild build --flake "$flake" ${build_host:+--build-host "$build_host"} --target-host "$via" --use-substitutes)
  case "$new" in /nix/store/*-nixos-system-*) ;; *) die "no system path from the build: $new" ;; esac

  # Arm first, then activate - both as units of their own on the host.
  # shellcheck disable=SC2154 # set by package.nix
  ssh_t "$via" bash -s -- "$new" "$minutes" "$rollback" <"$try_confirm_arm"

  # Wait for the activation, through whatever the change does to the
  # connection, then reach the host under its own name.
  deadline=$(($(date +%s) + minutes * 60 - 30))
  state=""
  while [ "$(date +%s)" -lt "$deadline" ]; do
    state=$(ssh_t "$addr" 'systemctl show -P ActiveState,Result nixos-confirm-activate.service | paste -sd/; readlink -f /run/current-system; systemctl is-active nixos-confirm-rollback.timer' 2>/dev/null | paste -sd' ' -) || state=""
    case "$state" in
      "inactive/success $new "*) break ;;
      failed/*) break ;;
    esac
    sleep 10
  done
  read -r act sys timer <<<"$state" || true
  if [ "${act:-}" != "inactive/success" ] || [ "${sys:-}" != "$new" ]; then
    echo "$addr did not come back on the new generation (last seen: ${state:-unreachable})." >&2
    if [ "$rollback" = reboot ]; then
      echo "It reboots into the old generation by itself when its timer runs out." >&2
    else
      echo "It rolls back by itself when its timer runs out; a reboot ends up in the old generation too." >&2
    fi
    ssh_t "$addr" 'journalctl -u nixos-confirm-activate -n 20 --no-pager' 2>/dev/null || true
    exit 1
  fi
  # The new generation runs; without the timer nothing would take it back.
  if [ "${timer:-}" != active ]; then
    echo "!!! $addr runs $branch but nixos-confirm-rollback.timer is ${timer:-unknown} - there is NO automatic way back." >&2
    if [ "$rollback" = reboot ]; then
      # Checked when arming: the boot default is the old generation.
      echo "!!! Check the host now; to go back by hand: ssh $addr systemctl reboot" >&2
    else
      echo "!!! Check the host now; to go back by hand: ssh $addr /nix/var/nix/profiles/system/bin/switch-to-configuration test" >&2
    fi
    exit 1
  fi

  # The loop may have ridden a master opened before the change: that only
  # shows the old session survived. One login of its own (ControlPath=none)
  # shows a new one gets in too. A failed login may be the workstation's
  # fault (a security key busy or not answering), so it can be tried again
  # while the timer leaves time.
  while ! ssh_t -o ControlPath=none "$addr" true; do
    echo "$addr answers only over the connection opened before the change - a new SSH login failed." >&2
    if [ "$(date +%s)" -lt "$deadline" ]; then
      read -r -p "Try the login again? The timer rolls back otherwise. [Y/n] " answer || answer=n
    else
      answer=n
    fi
    case "$answer" in
      "" | y | Y) ;;
      *)
        echo "It rolls back by itself when its timer runs out." >&2
        exit 1
        ;;
    esac
  done
  echo "$addr is reachable and runs $branch."
  read -r -p "Keep it? The timer rolls back otherwise. [y/N] " answer || answer=""
  if [ "$answer" != y ]; then
    if [ "$rollback" = reboot ]; then
      # The reboot may take the SSH session down before it returns.
      ssh_t "$addr" 'systemctl start --no-block nixos-confirm-rollback.service && systemctl stop nixos-confirm-rollback.timer' || true
      echo "rebooting $addr into the old generation now"
    else
      ssh_t "$addr" 'systemctl start --no-block nixos-confirm-rollback.service && systemctl stop nixos-confirm-rollback.timer'
      echo "rolling $addr back now"
    fi
    exit 1
  fi
  # shellcheck disable=SC2154 # set by package.nix
  ssh_t "$addr" bash -s -- "$new" <"$try_confirm_keep"
  set_hold "$addr" "$branch"
  echo "$addr now runs $branch, boots it and is held there. After the merge, deploy it from $base."
}

[ $# -gt 0 ] || {
  usage >&2
  exit 2
}
cmd=$1
shift

# Options shared by the commands that deploy; positional arguments in `args`.
build_host="" base=origin/main minutes=5 rollback=switch via=""
args=()
while [ $# -gt 0 ]; do
  case "$1" in
    --build-host) build_host=${2:?--build-host needs a host}; shift 2 ;;
    --base) base=${2:?--base needs a ref}; shift 2 ;;
    --minutes) minutes=${2:?--minutes needs a number}; shift 2 ;;
    --rollback) rollback=${2:?--rollback needs switch or reboot}; shift 2 ;;
    --via) via=${2:?--via needs a target}; shift 2 ;;
    -h | --help) usage; exit 0 ;;
    --*) die "unknown option $1" ;;
    *) args+=("$1"); shift ;;
  esac
done
case "$minutes" in '' | *[!0-9]* | 0) die "--minutes must be a positive number, not $minutes" ;; esac
case "$rollback" in switch | reboot) ;; *) die "--rollback must be switch or reboot, not $rollback" ;; esac

nargs() { [ "${#args[@]}" -eq "$1" ] || die "$cmd takes $2"; }

case "$cmd" in
  try)
    nargs 2 "<flake>#<attr> <target>"
    try "${args[0]}" "${args[1]}" "$build_host" "$base"
    ;;
  try-confirm)
    nargs 2 "<flake>#<attr> <target>"
    try_confirm "${args[0]}" "${args[1]}" "$build_host" "$base" "$minutes" "$rollback" "$via"
    ;;
  switch)
    nargs 2 "<flake>#<attr> <target>"
    confirm_check "${args[1]}"
    switch "${args[0]}" "${args[1]}" "$build_host"
    ;;
  hold-check)
    [ "${#args[@]}" -ge 1 ] && [ "${#args[@]}" -le 2 ] || die "hold-check takes <target> [<branch>]"
    hold_check "${args[0]}" "${args[1]:-}"
    ;;
  preflight)
    nargs 0 "no arguments besides --base"
    preflight "$base"
    ;;
  release)
    nargs 1 "<target>"
    ssh "${args[0]}" nixos-hold clear
    echo "hold on ${args[0]} dropped; it still runs the branch until the next deploy"
    ;;
  status)
    [ "${#args[@]}" -ge 1 ] || die "status takes <target>..."
    for t in "${args[@]}"; do
      printf '%-24s ' "$t"
      ssh "$t" nixos-hold status || true
    done
    ;;
  help) usage ;;
  *)
    usage >&2
    exit 2
    ;;
esac

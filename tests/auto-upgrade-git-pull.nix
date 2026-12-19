# Checks for pkgs/auto-upgrade-git-pull.nix, run by `nix flake check`
# (flake.nix: checks.<system>.auto-upgrade-git-pull). Builds a throwaway
# origin, signs with three keys generated right here - trusted, lock-only
# and a stranger - and asserts which tips the pull accepts and refuses.
# tests/lock/ is a lock before and after a nightly update; the refused
# variants of it are made here.
# Runs the package's `core`, the same script the wrapper execs, with the
# settings the wrapper would export pointed at the generated keys.
{ pkgs }:

let
  # Made-up signers only to get at `core`; the real list never enters here.
  pull = pkgs.callPackage ../pkgs/auto-upgrade-git-pull.nix { } {
    trustedSigners.example = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExampleExampleExampleExampleExampleExample";
  };
in
pkgs.runCommand "auto-upgrade-git-pull-tests"
  {
    nativeBuildInputs = [
      pkgs.git
      pkgs.openssh
      pkgs.jq
      pull.core
    ];
  }
  ''
    set -euo pipefail
    export HOME=$TMPDIR
    git config --global user.name test
    git config --global user.email test@example.org
    git config --global init.defaultBranch main
    git config --global gpg.format ssh
    git config --global advice.detachedHead false

    for k in workstation prebuild stranger; do
      ssh-keygen -q -t ed25519 -N "" -C "$k" -f $TMPDIR/$k
    done
    for k in workstation prebuild; do
      echo "$k namespaces=\"git\" $(cut -d' ' -f1,2 $TMPDIR/$k.pub)"
    done > $TMPDIR/allowed
    export AUTO_UPGRADE_GIT_ALLOWED_SIGNERS=$TMPDIR/allowed
    export AUTO_UPGRADE_GIT_TRUSTED=workstation
    export AUTO_UPGRADE_GIT_LOCK_ONLY=prebuild
    export AUTO_UPGRADE_GIT_LOCK_FILE=flake.lock
    # Input names, not node names: the fixture's `unstable` is the node
    # nixpkgs-unstable.
    export AUTO_UPGRADE_GIT_LOCK_ONLY_INPUTS="nixpkgs unstable"
    verify() { auto-upgrade-git-pull-core --verify HEAD; }

    git init -q --bare origin.git
    git clone -q origin.git work 2>/dev/null
    cd work

    # A new pin for nixpkgs, as a nightly update writes it.
    bump() {
      jq '.nodes.nixpkgs.locked.lastModified += 1' flake.lock > $TMPDIR/lock
      cp $TMPDIR/lock flake.lock
    }

    # commit <key|none> <file>... - change the files, commit, push
    commit() {
      local key=$1; shift
      for f in "$@"; do
        if [ "$f" = flake.lock ]; then bump; else echo "$RANDOM" >> "$f"; fi
      done
      git add "$@"
      if [ "$key" = none ]; then git commit -q -m "$*"
      else git -c user.signingkey=$TMPDIR/$key commit -q -S -m "$*"; fi
      git push -q origin HEAD:main
    }
    ok()     { echo "== ok: $1"; verify; }
    refuse() { echo "== refuse: $1"; if verify; then echo "FAIL: accepted: $1" >&2; exit 1; fi; }
    # lock <jq filter> <expected message> - a lock-only commit on a signed lock,
    # changed by the filter, is refused with that message.
    lock() {
      cp ${./lock/before.flake.lock} flake.lock; chmod u+w flake.lock
      git add flake.lock; git -c user.signingkey=$TMPDIR/workstation commit -q -S --allow-empty -m base
      jq "$1" ${./lock/after.flake.lock} > flake.lock
      git -c user.signingkey=$TMPDIR/prebuild commit -q -S -m lock flake.lock
      echo "== refuse: $2"
      if verify 2> $TMPDIR/err; then echo "FAIL: accepted: $1" >&2; exit 1; fi
      grep -F "$2" $TMPDIR/err || { echo "FAIL: not the message '$2':" >&2; cat $TMPDIR/err >&2; exit 1; }
    }

    cp ${./lock/before.flake.lock} flake.lock; chmod u+w flake.lock
    git add flake.lock
    commit workstation README;            ok     "trusted signer"
    commit none README;                   refuse "unsigned commit"
    commit workstation README;            ok     "trusted signer on top of an unsigned commit"
    commit stranger README;               refuse "key not in allowed signers"
    commit workstation README
    commit prebuild flake.lock;           ok     "lock-only signer, flake.lock only"
    commit prebuild flake.lock;           ok     "two lock-only commits in a row"
    commit prebuild README;               refuse "lock-only signer changing another file"
    commit workstation README
    commit prebuild flake.lock README;    refuse "lock-only signer changing flake.lock and another file"
    commit none README
    commit prebuild flake.lock;           refuse "lock-only signer on top of an unsigned commit"
    commit stranger README
    commit prebuild flake.lock;           refuse "lock-only signer on top of a stranger's commit"
    commit workstation README
    git -c user.signingkey=$TMPDIR/prebuild commit -q -S --allow-empty -m empty
    refuse "lock-only signer, empty commit"
    git reset -q --hard origin/main
    git checkout -q -b side HEAD~1
    bump; git add flake.lock; git commit -q -m side
    git checkout -q main
    git -c user.signingkey=$TMPDIR/prebuild merge -q -S --no-edit side
    refuse "lock-only signer on a merge commit"
    git reset -q --hard origin/main

    # What a lock-only commit may change within flake.lock.
    cp ${./lock/before.flake.lock} flake.lock; chmod u+w flake.lock
    git add flake.lock; git -c user.signingkey=$TMPDIR/workstation commit -q -S --allow-empty -m base
    cp ${./lock/after.flake.lock} flake.lock
    git -c user.signingkey=$TMPDIR/prebuild commit -q -S -m lock flake.lock
    ok "lock update of the listed inputs"

    lock '.nodes."home-manager".locked.rev = "6" * 40' "node home-manager: locked changed, not a listed input"
    lock '.nodes.nixpkgs.locked.owner = "someone"'     "node nixpkgs: locked.owner changed"
    lock '.nodes.nixpkgs.locked.repo = "other"'        "node nixpkgs: locked.repo changed"
    lock '.nodes.nixpkgs.locked.type = "gitlab"'       "node nixpkgs: locked.type changed"
    lock '.nodes.nixpkgs.locked.host = "example.org"'  "node nixpkgs: locked.host changed"
    lock '.nodes.nixpkgs.original.ref = "other"'       "node nixpkgs: original changed"
    lock '.nodes.nixpkgs.flake = false'                "node nixpkgs: flake changed"
    lock '.nodes.nixpkgs.locked.rev = "main"'          "node nixpkgs: locked.rev is not a commit hash"
    lock 'del(.nodes.nixpkgs.locked.narHash)'          "node nixpkgs: locked.narHash added or removed"
    lock '.nodes.extra = .nodes.nixpkgs'               "node extra: added"
    lock 'del(.nodes."home-manager")'                  "node home-manager: removed"
    lock '.nodes."home-manager".inputs.nixpkgs = ["unstable"]' "node home-manager: inputs changed, not a listed input"
    lock '.nodes.root.inputs.nixpkgs = "nixpkgs-unstable"'     "node root: inputs changed, not a listed input"
    lock '.nodes.nixpkgs.inputs = {}'                  "node nixpkgs: inputs changed"
    lock '.root = "nixpkgs"'                           "root changed"
    lock '., .'                                        "not a single JSON document"

    # Not the lock as a file, or not JSON at all.
    git -c user.signingkey=$TMPDIR/workstation commit -q -S --allow-empty -m base
    echo '{' > flake.lock
    git -c user.signingkey=$TMPDIR/prebuild commit -q -S -m lock flake.lock
    refuse "lock that is not JSON"
    cp ${./lock/before.flake.lock} flake.lock; chmod u+w flake.lock
    git -c user.signingkey=$TMPDIR/workstation commit -q -S -m base flake.lock
    ln -sf /nonexistent flake.lock
    git -c user.signingkey=$TMPDIR/prebuild commit -q -S -m lock flake.lock
    refuse "lock replaced by a symlink"
    git push -q -f origin HEAD:main
    rm flake.lock; cp ${./lock/before.flake.lock} flake.lock; chmod u+w flake.lock
    git -c user.signingkey=$TMPDIR/workstation commit -q -S -m base flake.lock
    git push -q origin HEAD:main

    # The full pull: a second checkout follows origin only to verified tips.
    git clone -q ../origin.git ../host 2>/dev/null
    commit none README
    before=$(git -C ../host rev-parse HEAD)
    if auto-upgrade-git-pull-core ../host; then echo "FAIL: pulled an unsigned tip" >&2; exit 1; fi
    [ "$(git -C ../host rev-parse HEAD)" = "$before" ] || { echo "FAIL: HEAD moved on refusal" >&2; exit 1; }
    echo "== ok: pull refused an unsigned tip, HEAD unchanged"
    commit workstation README
    commit prebuild flake.lock
    auto-upgrade-git-pull-core ../host
    [ "$(git -C ../host rev-parse HEAD)" = "$(git rev-parse HEAD)" ] || { echo "FAIL: verified tip not merged" >&2; exit 1; }
    echo "== ok: pull fast-forwarded to a lock commit on a signed tip"
    auto-upgrade-git-pull-core ../host | grep -q "up to date"
    echo "== ok: nothing new, nothing verified"

    touch $out
  ''

# Checks for pkgs/auto-upgrade-git-pull.nix, run by `nix flake check`
# (flake.nix: checks.<system>.auto-upgrade-git-pull). Builds a throwaway
# origin, signs with three keys generated right here - trusted, lock-only
# and a stranger - and asserts which tips the pull accepts and refuses.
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
    verify() { auto-upgrade-git-pull-core --verify HEAD; }

    git init -q --bare origin.git
    git clone -q origin.git work 2>/dev/null
    cd work

    # commit <key|none> <file>... - change the files, commit, push
    commit() {
      local key=$1; shift
      for f in "$@"; do echo "$RANDOM" >> "$f"; done
      git add "$@"
      if [ "$key" = none ]; then git commit -q -m "$*"
      else git -c user.signingkey=$TMPDIR/$key commit -q -S -m "$*"; fi
      git push -q origin HEAD:main
    }
    ok()     { echo "== ok: $1"; verify; }
    refuse() { echo "== refuse: $1"; if verify; then echo "FAIL: accepted: $1" >&2; exit 1; fi; }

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
    echo side >> flake.lock; git add flake.lock; git commit -q -m side
    git checkout -q main
    git -c user.signingkey=$TMPDIR/prebuild merge -q -S --no-edit side
    refuse "lock-only signer on a merge commit"
    git reset -q --hard origin/main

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

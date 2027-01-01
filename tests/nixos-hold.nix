# Checks for pkgs/nixos-hold.nix, run by `nix flake check`: set, get,
# status, merged (held commit merged or not, unknown commit) and clear,
# against a hold file and a git repository in the build directory.
{ pkgs }:

let
  hold = pkgs.callPackage ../pkgs/nixos-hold.nix { } { holdFile = "./hold"; };
in
pkgs.runCommand "nixos-hold-tests"
  {
    nativeBuildInputs = [
      pkgs.git
      hold
    ];
  }
  ''
    set -euo pipefail
    export HOME=$TMPDIR
    cd "$TMPDIR"
    git config --global user.name test
    git config --global user.email test@example.org
    git config --global init.defaultBranch main
    git init -q repo
    git -C repo commit -q --allow-empty -m one
    merged=$(git -C repo rev-parse HEAD)
    git -C repo checkout -q -b topic
    git -C repo commit -q --allow-empty -m two
    topic=$(git -C repo rev-parse HEAD)
    git -C repo checkout -q main

    fail() { echo "FAIL: $*" >&2; exit 1; }

    [ "$(nixos-hold status)" = "no holds" ] || fail "status without a hold"
    [ -z "$(nixos-hold get)" ] || fail "get without a hold prints something"
    nixos-hold merged repo || fail "merged without a hold must exit 0"
    echo "== ok: no hold"

    nixos-hold set topic "$topic" "alice@workstation"
    [ "$(nixos-hold get)" = "topic $topic" ] || fail "get after set: $(nixos-hold get)"
    nixos-hold status | grep -q "^held by branch topic at $topic since .* by alice@workstation$" || fail "status: $(nixos-hold status)"
    if nixos-hold merged repo; then fail "an unmerged hold lets merged exit 0"; fi
    [ -e hold ] || fail "an unmerged hold was removed"
    echo "== ok: unmerged hold blocks"

    nixos-hold set gone 0123456789abcdef0123456789abcdef01234567 bob
    if nixos-hold merged repo; then fail "a commit the repo does not know counts as merged"; fi
    echo "== ok: unknown commit blocks"

    nixos-hold set topic "$merged" alice
    nixos-hold merged repo | grep -q "is merged, removing the hold" || fail "merged hold not reported"
    [ ! -e hold ] || fail "a merged hold was not removed"
    echo "== ok: merged hold lifted"

    nixos-hold set topic "$topic" alice
    nixos-hold clear
    [ ! -e hold ] || fail "clear left the hold"
    echo "== ok: clear"

    rc=0
    nixos-hold set too few 2>/dev/null || rc=$?
    [ "$rc" -eq 2 ] || fail "set with too few arguments: exit $rc, not 2"
    rc=0
    nixos-hold frobnicate 2>/dev/null || rc=$?
    [ "$rc" -eq 2 ] || fail "unknown command: exit $rc, not 2"
    echo "== ok: usage errors"

    touch $out
  ''

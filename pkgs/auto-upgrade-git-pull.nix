# auto-upgrade-git-pull: fast-forward a checkout to its upstream, but only
# to a commit whose SSH signature checks out. Used by
# modules/auto-upgrade.nix (the nightly upgrade), by other units that pull
# the same checkout (through its verifySignatures.package) and by hand;
# tested by tests/auto-upgrade-git-pull.nix.
#
#   auto-upgrade-git-pull <dir>           fetch, verify @{upstream}, merge --ff-only
#   auto-upgrade-git-pull --verify <rev>  only verify <rev> (in the current directory)
#
# The rule, walked from the commit to be merged:
#   - signed by a trusted signer: accepted, and everything before it with it.
#     The signer vouches for the whole history it signed on top of.
#   - signed by a lock-only signer: accepted only if it has exactly one
#     parent, changes `lockFile` and nothing else, and within it only
#     moves the pins of the inputs in `lockOnlyInputs` (below); then its
#     parent is checked the same way. So a host that signs the nightly lock
#     update cannot launder anything else - not its own changes, not an
#     unsigned commit someone slipped in underneath, and not a lock that
#     points an input somewhere else.
#
# Within `lockFile`, compared with the parent's: `lockOnlyInputs` names
# inputs of the flake itself (the keys of the root node's `inputs`). In the
# node of each, `locked.rev`, `locked.narHash`, `locked.lastModified` and,
# for git inputs, `locked.revCount` may change. Everything else must stay as
# it is: `original`, the rest of `locked`, the node's edges, every other
# node, and the set of nodes. The revision itself is not judged: which
# commits `owner/repo` can serve is up to the forge.
#   - anything else (unsigned, unknown key, bad signature): refused.
#
# `%G?` and `%GS` rather than `git verify-commit`: the latter would refuse
# an unknown key as well (git 2.54: `%G?` = U, exit 1), but the signer's
# name from the allowed-signers file is what picks one of the two rules.
#
# A merge made on github.com carries GitHub's PGP signature; git then tries
# gpg, which is deliberately not here ("cannot run gpg"), and `%G?` is N -
# refused like any other commit outside the list.
#
# Two layers: `core` reads its settings from the environment, so the test
# can run it against keys generated at build time; the package itself is a
# wrapper that fixes those settings to the signers given here.
{
  lib,
  writeShellApplication,
  writeText,
  git,
  openssh,
  coreutils,
  jq,
}:

{
  trustedSigners,
  lockOnlySigners ? { },
  lockOnlyInputs ? [ ],
  lockFile ? "flake.lock",
}:

let
  names = builtins.attrNames;

  # Prints the first thing a lock-only commit may not change, nothing if the
  # new lock is acceptable. $old and $new are the two lock files, slurped.
  lockCheck = writeText "auto-upgrade-git-lock-check.jq" ''
    def moving: { rev: "string", narHash: "string", lastModified: "number", revCount: "number" };
    def differing($a; $b):
      (($a | keys) + ($b | keys) | unique)[] as $f
      | select(($a | has($f)) != ($b | has($f)) or $a[$f] != $b[$f])
      | $f;
    def pin($k; $a; $b):
      ($a.locked // {}) as $al | ($b.locked // {}) as $bl
      | (differing($a | del(.locked); $b | del(.locked)) | "node \($k): \(.) changed"),
        (differing($al; $bl) as $f
          | if (moving | has($f) | not) then "node \($k): locked.\($f) changed"
            elif ($al | has($f)) != ($bl | has($f)) then "node \($k): locked.\($f) added or removed"
            elif ($bl[$f] | type) != moving[$f] then "node \($k): locked.\($f) is not a \(moving[$f])"
            elif $f == "rev" and ($bl.rev | test("^([0-9a-f]{40}|[0-9a-f]{64})$") | not) then "node \($k): locked.rev is not a commit hash"
            else empty end);
    if ($old | length) != 1 or ($new | length) != 1 then "not a single JSON document"
    else
      $old[0] as $o | $new[0] as $n
      | [ ($inputs_allowed | split(" "))[] as $i | $o.nodes[$o.root].inputs[$i] | strings ] as $listed
      | first(
          (differing($o | del(.nodes); $n | del(.nodes)) | "\(.) changed"),
          (($n.nodes | keys) - ($o.nodes | keys) | .[] | "node \(.): added"),
          (($o.nodes | keys) - ($n.nodes | keys) | .[] | "node \(.): removed"),
          ($o.nodes | keys[] as $k
            | $o.nodes[$k] as $a | $n.nodes[$k] as $b
            | select($a != $b)
            | if any($listed[]; . == $k) then pin($k; $a; $b)
              else differing($a; $b) as $f | "node \($k): \($f) changed, not a listed input"
              end)
        )
    end
  '';

  core = writeShellApplication {
    name = "auto-upgrade-git-pull-core";
    runtimeInputs = [
      git
      openssh
      coreutils
      jq
    ];
    text = ''
      allowed=$AUTO_UPGRADE_GIT_ALLOWED_SIGNERS
      trusted=" $AUTO_UPGRADE_GIT_TRUSTED "
      lockonly=" $AUTO_UPGRADE_GIT_LOCK_ONLY "
      lockfile=$AUTO_UPGRADE_GIT_LOCK_FILE
      lockinputs=$AUTO_UPGRADE_GIT_LOCK_ONLY_INPUTS

      die() { echo "auto-upgrade-git-pull: $*" >&2; exit 1; }
      sig() { git -c gpg.format=ssh -c gpg.ssh.allowedSignersFile="$allowed" log -1 --format="$1" "$2"; }

      # A symlink or a submodule in place of the lock is not compared but refused.
      regular() { [[ "$(git ls-tree "$1" -- "$lockfile")" == "100644 blob "* ]]; }

      verify() {
        local rev status signer parents changed refused
        rev=$(git rev-parse --verify --quiet "$1^{commit}") || die "$1: no such commit"
        while :; do
          status=$(sig %G? "$rev")
          [ "$status" = G ] || die "$rev: no good signature from an allowed signer (git %G? = $status) - refusing"
          signer=$(sig %GS "$rev")
          case "$trusted" in *" $signer "*)
            echo "auto-upgrade-git-pull: $rev signed by $signer"
            return 0 ;;
          esac
          case "$lockonly" in *" $signer "*) ;; *)
            die "$rev: signer $signer is not allowed" ;;
          esac
          parents=$(git rev-list --parents -n 1 "$rev" | wc -w)
          [ "$parents" -eq 2 ] || die "$rev: signed by lock-only $signer but is not a plain commit with one parent"
          changed=$(git diff-tree --no-commit-id --name-only -r "$rev")
          [ "$changed" = "$lockfile" ] || die "$rev: signed by lock-only $signer but changes more than $lockfile: $(echo "$changed" | tr '\n' ' ')"
          { regular "$rev^" && regular "$rev"; } || die "$rev: signed by lock-only $signer but $lockfile is not a regular file before and after"
          refused=$(jq -nr --arg inputs_allowed "$lockinputs" \
            --slurpfile old <(git cat-file blob "$rev^:$lockfile") \
            --slurpfile new <(git cat-file blob "$rev:$lockfile") \
            -f ${lockCheck}) || die "$rev: signed by lock-only $signer but $lockfile cannot be compared - refusing"
          [ -z "$refused" ] || die "$rev: signed by lock-only $signer but $lockfile: $refused - refusing"
          echo "auto-upgrade-git-pull: $rev signed by $signer, $lockfile only, listed inputs only"
          rev=$(git rev-parse "$rev^")
        done
      }

      if [ "''${1:-}" = --verify ]; then
        [ $# -eq 2 ] || die "usage: auto-upgrade-git-pull --verify <rev>"
        verify "$2"
        exit 0
      fi
      [ $# -eq 1 ] || die "usage: auto-upgrade-git-pull <dir> | --verify <rev>"

      cd "$1"
      git fetch --quiet
      upstream=$(git rev-parse --verify '@{upstream}^{commit}')
      # Nothing new: nothing to verify. Also keeps a checkout whose own HEAD
      # predates signing working until the first signed commit arrives.
      if git merge-base --is-ancestor "$upstream" HEAD; then
        echo "auto-upgrade-git-pull: up to date"
        exit 0
      fi
      verify "$upstream"
      # The commit just verified, by hash - not @{upstream}, which another
      # fetch could have moved meanwhile.
      git merge --ff-only --quiet "$upstream"
    '';
  };

  # ssh-keygen's allowed-signers format: one principal and key per line,
  # limited to git's signature namespace.
  line = principal: key: ''${principal} namespaces="git" ${lib.trim key}'';
  allowedSigners = writeText "auto-upgrade-git-allowed-signers" (
    lib.concatStrings (lib.mapAttrsToList (p: k: line p k + "\n") (trustedSigners // lockOnlySigners))
  );
in
assert lib.assertMsg (
  trustedSigners != { }
) "auto-upgrade-git-pull: trustedSigners must not be empty";
assert lib.assertMsg (builtins.all (p: builtins.match "[A-Za-z0-9._@-]+" p != null) (
  names (trustedSigners // lockOnlySigners)
)) "auto-upgrade-git-pull: signer names may only use letters, digits and ._@-";
assert lib.assertMsg (
  lib.intersectLists (names trustedSigners) (names lockOnlySigners) == [ ]
) "auto-upgrade-git-pull: a signer cannot be both trusted and lock-only";
assert lib.assertMsg (lockOnlySigners == { } || lockOnlyInputs != [ ])
  "auto-upgrade-git-pull: lockOnlySigners needs lockOnlyInputs, the inputs they may move (e.g. [ \"nixpkgs\" ])";
assert lib.assertMsg (builtins.all (
  i: builtins.match "[A-Za-z0-9_'+-]+" i != null
) lockOnlyInputs) "auto-upgrade-git-pull: lockOnlyInputs are names of the flake's own inputs";

(writeShellApplication {
  name = "auto-upgrade-git-pull";
  text = ''
    export AUTO_UPGRADE_GIT_ALLOWED_SIGNERS=${allowedSigners}
    export AUTO_UPGRADE_GIT_TRUSTED=${lib.escapeShellArg (toString (names trustedSigners))}
    export AUTO_UPGRADE_GIT_LOCK_ONLY=${lib.escapeShellArg (toString (names lockOnlySigners))}
    export AUTO_UPGRADE_GIT_LOCK_FILE=${lib.escapeShellArg lockFile}
    export AUTO_UPGRADE_GIT_LOCK_ONLY_INPUTS=${lib.escapeShellArg (toString lockOnlyInputs)}
    exec ${lib.getExe core} "$@"
  '';
}).overrideAttrs
  (old: {
    passthru = (old.passthru or { }) // {
      inherit core allowedSigners;
    };
  })

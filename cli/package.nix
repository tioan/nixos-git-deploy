# nixos-git-deploy, the workstation side of holds and tries
# (nixos-git-deploy.sh), with the scripts it feeds to the host.
{
  lib,
  writeShellApplication,
  git,
  openssh,
  coreutils,
  nixos-rebuild-ng,
}:

writeShellApplication {
  name = "nixos-git-deploy";
  runtimeInputs = [
    git
    openssh
    coreutils
    nixos-rebuild-ng
  ];
  text = ''
    try_confirm_arm=${./try-confirm-arm.sh}
    try_confirm_keep=${./try-confirm-keep.sh}
    confirm_guard=${./confirm-guard.sh}
  ''
  + builtins.readFile ./nixos-git-deploy.sh;
  meta = {
    description = "Try a topic branch on a NixOS host - held, or with automatic rollback unless confirmed";
    license = lib.licenses.mit;
    mainProgram = "nixos-git-deploy";
  };
}

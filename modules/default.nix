# All modules of git-deploy; each one does nothing until it is enabled.
# The metrics need services.textfileMetrics (github:tioan/nixos-textfile-metrics),
# which the flake's nixosModules.default brings along.
{
  imports = [
    ./auto-upgrade.nix
    ./hold.nix
    ./prebuild.nix
    ./try-confirm-watchdog.nix
  ];
}

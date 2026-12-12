{
  description = "Pull-based NixOS deploys from a git checkout: signature-checked nightly upgrades, a nightly flake.lock prebuild, deploy holds, and tries with automatic rollback unless confirmed";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
  inputs.textfile-metrics.url = "github:tioan/nixos-textfile-metrics/v0.1.0";
  inputs.textfile-metrics.inputs.nixpkgs.follows = "nixpkgs";

  outputs =
    { nixpkgs, textfile-metrics, ... }:
    let
      inherit (nixpkgs) lib;
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
      ];
      forSystems = f: lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
      # The metrics of the upgrade and the hold are textfile-metrics writers.
      withMetrics = module: {
        imports = [
          textfile-metrics.nixosModules.default
          module
        ];
      };
    in
    {
      nixosModules = {
        default = withMetrics ./modules/default.nix;
        auto-upgrade = withMetrics ./modules/auto-upgrade.nix;
        hold = withMetrics ./modules/hold.nix;
        prebuild = withMetrics ./modules/prebuild.nix;
        try-confirm-watchdog = ./modules/try-confirm-watchdog.nix;
      };

      lib = {
        # The verifying pull for given signers, for a host or a workstation
        # that pulls the same repository outside the NixOS module:
        #   mkAutoUpgradeGitPull pkgs { trustedSigners = { ... }; lockOnlySigners = { ... }; }
        mkAutoUpgradeGitPull = pkgs: pkgs.callPackage ./pkgs/auto-upgrade-git-pull.nix { };
      };

      packages = forSystems (pkgs: {
        default = pkgs.callPackage ./cli/package.nix { };
        nixos-git-deploy = pkgs.callPackage ./cli/package.nix { };
        nixos-hold = pkgs.callPackage ./pkgs/nixos-hold.nix { } { };
      });

      checks =
        forSystems (pkgs: {
          # The signature rules: signed, unsigned, unknown key, lock-only
          # commits that change more or sit on an unsigned one.
          auto-upgrade-git-pull = import ./tests/auto-upgrade-git-pull.nix { inherit pkgs; };
          nixos-hold = import ./tests/nixos-hold.nix { inherit pkgs; };
          # Builds, and so runs shellcheck on, the CLI.
          nixos-git-deploy = pkgs.callPackage ./cli/package.nix { };
        })
        // {
          x86_64-linux =
            let
              pkgs = nixpkgs.legacyPackages.x86_64-linux;
            in
            {
              auto-upgrade-git-pull = import ./tests/auto-upgrade-git-pull.nix { inherit pkgs; };
              nixos-hold = import ./tests/nixos-hold.nix { inherit pkgs; };
              nixos-git-deploy = pkgs.callPackage ./cli/package.nix { };
              # NixOS VM tests: the nightly upgrade with holds, the nightly
              # prebuild that owns flake.lock, and the host side of
              # try-confirm with both ways back and the watchdog.
              auto-upgrade = import ./tests/auto-upgrade.nix {
                inherit pkgs;
                textfileMetrics = textfile-metrics.nixosModules.default;
              };
              prebuild = import ./tests/prebuild.nix {
                inherit pkgs;
                textfileMetrics = textfile-metrics.nixosModules.default;
              };
              # A switch inside the upgrade window (tioan/nixlab#1215).
              upgrade-window = import ./tests/upgrade-window.nix {
                inherit pkgs;
                textfileMetrics = textfile-metrics.nixosModules.default;
              };
              try-confirm = import ./tests/try-confirm.nix { inherit pkgs; };
            };
        };

      formatter = forSystems (pkgs: pkgs.nixfmt-tree);
    };
}

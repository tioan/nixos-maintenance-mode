{
  description = "Maintenance mode and error pages for nginx and Traefik on NixOS: a flag file switches a name to a 503 page";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
    # The `hardening` sandbox option the units use.
    textfile-metrics.url = "github:tioan/nixos-textfile-metrics/v0.1.0";
    textfile-metrics.inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs =
    { nixpkgs, textfile-metrics, ... }:
    let
      inherit (nixpkgs) lib;
      forSystems = systems: f: lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
      modules = ./modules;
      hardening = textfile-metrics.nixosModules.hardening;
    in
    {
      nixosModules = {
        default = {
          imports = [
            ./modules/maintenance-mode.nix
            hardening
          ];
        };
        # The same, with the bypass token from sops-nix (the host imports
        # sops-nix itself).
        sops = {
          imports = [
            ./modules/maintenance-mode-sops.nix
            hardening
          ];
        };
      };

      checks =
        forSystems [ "aarch64-darwin" ] (pkgs: {
          # Module evaluation and the generated configuration, no VM.
          maintenance-mode-eval = import ./tests/maintenance-mode-eval.nix {
            inherit pkgs modules hardening;
          };
        })
        // {
          x86_64-linux = {
            maintenance-mode-eval = import ./tests/maintenance-mode-eval.nix {
              pkgs = nixpkgs.legacyPackages.x86_64-linux;
              inherit modules hardening;
            };
            # NixOS VM test: nginx and Traefik in front of a live and a dead
            # backend, flags, bypass, error pages.
            maintenance-mode = import ./tests/maintenance-mode.nix {
              pkgs = nixpkgs.legacyPackages.x86_64-linux;
              inherit modules hardening;
            };
          };
        };

      formatter = forSystems [ "x86_64-linux" "aarch64-darwin" ] (pkgs: pkgs.nixfmt-tree);
    };
}

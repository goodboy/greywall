{
  description = "greywall — deny-by-default command sandbox";

  # Per-system outputs (devShells, packages, apps) live in ./nix/default.nix.
  # The overlay stays here because it's system-agnostic in shape.

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
  };

  outputs = { self, nixpkgs, flake-utils, ... }:
    flake-utils.lib.eachDefaultSystem (system:
      import ./nix { inherit self nixpkgs system; }
    ) // {
      overlays.default = final: prev: {
        greywall = self.packages.${prev.stdenv.hostPlatform.system}.greywall;
        greyproxy = self.packages.${prev.stdenv.hostPlatform.system}.greyproxy;
      };
    };
}

# The jita CLI, for requesting just-in-time cluster access
# (kubernetes/projects/core/jita). Keep it on the same release as the
# cluster's jita.
{ inputs, ... }:
{
  flake-file.inputs.jita = {
    url = "github:axolotlcloud/jita/v0.3.0";
    inputs.nixpkgs.follows = "nixpkgs";
  };

  den.aspects.dennis.homeManager =
    { pkgs, ... }:
    {
      home.packages = [
        # Upstream v0.3.0 did not refresh vendorHash in flake.nix after adding
        # Talos dependencies to go.mod; drop this override on the next release.
        (inputs.jita.packages.${pkgs.stdenv.hostPlatform.system}.jita.overrideAttrs (old: {
          goModules = old.goModules.overrideAttrs {
            outputHash = "sha256-ukLKHAAoh5IuLoTcovJb8BS3FjJmD9h43FrU58/fXeM=";
          };
        }))
      ];
    };
}

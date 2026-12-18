# The jita CLI, for requesting just-in-time cluster access
# (kubernetes/projects/core/jita). Keep it on the same release as the
# cluster's jita.
{ inputs, ... }:
{
  flake-file.inputs.jita = {
    url = "github:axolotlcloud/jita/v0.3.1";
    inputs.nixpkgs.follows = "nixpkgs";
  };

  den.aspects.dennis.homeManager =
    { pkgs, ... }:
    {
      home.packages = [
        inputs.jita.packages.${pkgs.stdenv.hostPlatform.system}.jita
      ];
    };
}

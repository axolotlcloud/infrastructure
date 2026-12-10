# The jita CLI, for requesting just-in-time cluster access
# (kubernetes/projects/core/jita). It's pinned to the same commit as the
# cluster's jita; move both to v0.1.0 once it's released.
{ inputs, ... }:
{
  flake-file.inputs.jita = {
    url = "github:axolotlcloud/jita/642cb72c1d0880a2353402bb09244c2047cda044";
    inputs.nixpkgs.follows = "nixpkgs";
  };

  den.aspects.dennis.homeManager =
    { pkgs, ... }:
    {
      home.packages = [ inputs.jita.packages.${pkgs.stdenv.hostPlatform.system}.jita ];
    };
}

# A second package set from nixos-unstable, as the `unstable` module argument,
# for tools that move faster than the stable release. It takes the host's
# nixpkgs config, so unfree packages allowed there (den.batteries.unfree) are
# allowed here too.
{ den, inputs, ... }:
let
  unstable = system: config: import inputs.nixpkgs-unstable { inherit system config; };
in
{
  den.aspects.pkgs-unstable = {
    os =
      { host, config, ... }:
      {
        _module.args.unstable = unstable host.system config.nixpkgs.config;
      };
    homeManager =
      { host, osConfig, ... }:
      {
        _module.args.unstable = unstable host.system osConfig.nixpkgs.config;
      };
  };
  den.default.includes = [ den.aspects.pkgs-unstable ];
}

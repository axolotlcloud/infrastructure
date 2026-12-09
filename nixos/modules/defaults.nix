{ lib, den, ... }:
{
  den.default.nixos.system.stateVersion = "26.11";
  den.default.homeManager.home.stateVersion = "26.11";

  # Home Manager for every user unless they say otherwise.
  den.schema.user.classes = lib.mkDefault [ "homeManager" ];

  den.schema.host.includes = [
    # comin picks its nixosConfiguration by hostname.
    den.batteries.hostname
    # hosts accept what their users deliver through `provides.to-hosts`
    # (explicit since den 0.20; the implicit default ends 2027-01-01)
    den.batteries.mutual-provider
  ];
}

# herdr-core on the devbox. The Herdr apps (desktop and mobile) connect to it
# over SSH, so keep it at the same version as ~/nixos/modules/apps/herdr.nix.
# No herdr TUI: it runs its own server, so anything started in it would be
# invisible to the apps.
{
  den.aspects.dennis.homeManager =
    { pkgs, ... }:
    let
      # Upstream's static build; not in nixpkgs at this version. To update,
      # bump `version` and replace the hash (`nix store prefetch-file <url>`).
      herdr-core = pkgs.stdenv.mkDerivation rec {
        pname = "herdr-core";
        version = "0.1.23";

        src = pkgs.fetchurl {
          url = "https://releases.herdr.dev/core/${version}/herdr-core-linux-x86_64.tar.gz";
          hash = "sha256-wneaGD2NrlGD4Io0krf8sk6V1domOGQoNlqISpwCBm0=";
        };

        sourceRoot = ".";

        installPhase = ''
          runHook preInstall
          install -Dm755 herdr-core $out/bin/herdr-core
          ln -s herdr-core $out/bin/hc
          runHook postInstall
        '';
      };
    in
    {
      home.packages = [ herdr-core ];
    };
}

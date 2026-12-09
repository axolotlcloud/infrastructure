# comin pulls this repo's main branch and switches the devbox to
# nixosConfigurations.devbox, so a push to main deploys it.
{ inputs, ... }:
{
  den.aspects.devbox.nixos = {
    imports = [ inputs.comin.nixosModules.comin ];

    services.comin = {
      enable = true;
      remotes = [
        {
          name = "origin";
          url = "https://github.com/axolotlcloud/infrastructure.git";
          branches.main.name = "main";
        }
      ];
      repositorySubdir = "nixos";
    };
  };
}

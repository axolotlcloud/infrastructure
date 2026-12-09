# dennis on the devbox. Agents run as this user, so it gets no sudo (no
# primary-user battery) and no credentials beyond the cluster's read-only token.
{ den, ... }:
{
  den.aspects.dennis = {
    includes = [
      den.batteries.define-user
      (den.batteries.user-shell "zsh")
    ];

    user = {
      # Keeps herdr-core running after the last SSH session closes.
      linger = true;
      openssh.authorizedKeys.keyFiles = [
        ../../resources/authorized_keys
        ../../resources/authorized_keys_mobile
      ];
    };

    homeManager =
      { pkgs, ... }:
      {
        programs.zsh = {
          enable = true;
          enableCompletion = true;
          autosuggestion.enable = true;
          syntaxHighlighting.enable = true;
          oh-my-zsh = {
            enable = true;
            theme = "robbyrussell";
            plugins = [
              "argocd"
              "gh"
              "git"
              "helm"
              "istioctl"
              "kubectl"
              "mise"
              "npm"
              "opentofu"
              "systemd"
              "uv"
            ];
          };
        };

        # Project environments, as on the workstation: direnv for flakes and
        # devenv, mise for tool versions.
        programs.direnv = {
          enable = true;
          enableZshIntegration = true;
          mise.enable = true;
          nix-direnv.enable = true;
        };

        programs.mise = {
          enable = true;
          enableZshIntegration = true;
          globalConfig.settings = {
            all_compile = false;
            activate_shims = false;
            # Agents install whatever a project asks for; a week's delay keeps
            # a freshly compromised release from landing here first.
            minimum_release_age = "7d";
          };
        };

        # Commits are the agent app's (hosts/devbox/github.nix), unsigned.
        programs.git = {
          enable = true;
          settings = {
            advice.diverging = false;
            core.editor = "nvim";
            init.defaultBranch = "main";
            pull.ff = "only";
            push.autoSetupRemote = true;
          };
        };

        home.packages = with pkgs; [
          curl
          devenv
          fd
          htop
          jq
          neovim
          nodejs
          prek # pre-commit hooks
          ripgrep
          yq

          # Nix
          nixd
          nixfmt

          # Infrastructure (read-only from here)
          opentofu

          # Native modules (node-gyp, Python wheels) build with these.
          gcc
          gnumake
          python3
        ];
      };
  };
}

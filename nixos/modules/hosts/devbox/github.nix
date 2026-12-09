# GitHub as the axolotl-agent GitHub App, not as Dennis: agents' commits,
# pushes, PRs and issues are the app's, limited to the repos it's installed on
# (just axolotlcloud/infrastructure) and to its permissions (write on
# contents, pull requests, issues, and commit statuses; read on the rest,
# never workflows). comin.nix uses the commit statuses permission.
# Main's ruleset keeps it to branches and PRs.
#
# The app's private key is the devbox-github-app SealedSecret, attached as a
# disk (serial "github") and mounted under /root, where only root can read it.
# Root mints a one-hour installation token every 30 minutes into
# /run/github-app/token. Agents (dennis) read only that, so the most they could
# leak is a token that expires within the hour; the key never leaves root.
let
  app = {
    id = "6128415";
    installationId = "190737353";
    slug = "axolotl-agent";
    botUserId = "366819636";
  };
  keyDir = "/root/github-app";
  tokenDir = "/run/github-app";
  tokenFile = "${tokenDir}/token";
in
{
  den.aspects.devbox.nixos =
    { pkgs, ... }:
    {
      fileSystems.${keyDir} = {
        device = "/dev/disk/by-id/virtio-github";
        fsType = "iso9660";
        options = [
          "ro"
          "nofail"
        ];
      };

      systemd.tmpfiles.rules = [ "d ${tokenDir} 0750 root users -" ];

      systemd.services.github-app-token = {
        description = "Mint a GitHub App installation token for agents";
        wants = [ "network-online.target" ];
        after = [ "network-online.target" ];
        unitConfig.RequiresMountsFor = keyDir;
        serviceConfig = {
          Type = "oneshot";
          Restart = "on-failure";
          RestartSec = 30;
        };
        path = [
          pkgs.coreutils
          pkgs.gh-token
        ];
        script = ''
          umask 0027
          gh-token generate \
            --app-id ${app.id} \
            --installation-id ${app.installationId} \
            --key ${keyDir}/private-key.pem \
            --token-only > ${tokenFile}.new
          chgrp users ${tokenFile}.new
          mv ${tokenFile}.new ${tokenFile}
        '';
      };
      # Tokens last an hour; renewing every 30 minutes means one never has
      # less than half an hour left.
      systemd.timers.github-app-token = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "0";
          OnUnitActiveSec = "30min";
        };
      };
    };

  den.aspects.dennis.homeManager =
    { pkgs, ... }:
    let
      # git's credential helper protocol: answer `get` with the current token.
      credentialHelper = pkgs.writeShellScript "github-app-credential" ''
        [ "$1" = get ] || exit 0
        echo username=x-access-token
        echo "password=$(cat ${tokenFile})"
      '';
      # gh reads GH_TOKEN on every run, so it always uses the current token.
      gh = pkgs.writeShellScriptBin "gh" ''
        GH_TOKEN=$(cat ${tokenFile})
        export GH_TOKEN
        exec ${pkgs.gh}/bin/gh "$@"
      '';
    in
    {
      home.packages = [ gh ];

      programs.git.settings = {
        # The bot's noreply address, which GitHub links to the app.
        user = {
          name = "${app.slug}[bot]";
          email = "${app.botUserId}+${app.slug}[bot]@users.noreply.github.com";
        };
        # "" first clears any other helper.
        credential."https://github.com".helper = [
          ""
          "${credentialHelper}"
        ];
        # The token works over HTTPS only.
        url."https://github.com/".insteadOf = [
          "git@github.com:"
          "ssh://git@github.com/"
        ];
      };
    };
}

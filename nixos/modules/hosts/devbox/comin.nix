# comin pulls this repo's main branch and switches the devbox to
# nixosConfigurations.devbox, so a push to main deploys it.
# comin-commit-status reports its progress as a comin/devbox commit status.
{ inputs, ... }:
{
  den.aspects.devbox.nixos =
    { lib, pkgs, ... }:
    let
      setCommitStatuses = pkgs.writeShellApplication {
        name = "comin-commit-status";
        runtimeInputs = [
          pkgs.curl
          pkgs.grpcurl
          pkgs.jq
        ];
        text = ''
          comin() {
            grpcurl -plaintext -unix \
              -import-path ${inputs.comin}/pkg/protobuf -proto services.proto \
              /var/lib/comin/grpc.sock "protobuf.Comin/$1"
          }

          # The last status sent for each commit, to skip repeats.
          declare -A sent

          set_status() {
            local sha=$1 state=$2 description=$3
            [ "''${sent[$sha]:-}" = "$state $description" ] && return
            jq -n \
              --arg state "$state" \
              --arg description "$description" \
              '{state: $state, context: "comin/devbox", description: $description}' |
              # A header file keeps the token out of curl's command line.
              curl --fail --silent --show-error --retry 3 \
                --header @<(printf 'Authorization: Bearer %s\n' "$(cat /run/github-app/token)") \
                --header "Accept: application/vnd.github+json" \
                --data @- \
                "https://api.github.com/repos/axolotlcloud/infrastructure/statuses/$sha" \
                > /dev/null
            sent[$sha]="$state $description"
          }

          update() {
            while IFS=$'\t' read -r sha state description; do
              set_status "$sha" "$state" "$description" || true
            done < <(comin GetState | jq -r -f ${./comin-commit-status.jq})
          }

          # Reread comin's state on every event. The stream ends when comin
          # restarts, and systemd restarts this.
          update
          while read -r _; do
            update
          done < <(comin Events | jq -c --unbuffered .)
        '';
      };
    in
    {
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

      systemd.services.comin-commit-status = {
        description = "Set GitHub commit statuses for comin's deployments";
        wantedBy = [ "multi-user.target" ];
        wants = [ "network-online.target" ];
        after = [
          "comin.service"
          "network-online.target"
        ];
        serviceConfig = {
          ExecStart = lib.getExe setCommitStatuses;
          Restart = "always";
          RestartSec = 10;
          # Any user can use comin's socket, and the users group can read the token.
          DynamicUser = true;
          SupplementaryGroups = [ "users" ];
        };
      };
    };
}

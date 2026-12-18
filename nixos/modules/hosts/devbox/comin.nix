# comin pulls this repo's main branch and switches the devbox to
# nixosConfigurations.devbox, so a push to main deploys it.
# comin-check-run reports its progress as the "comin / devbox" check run.
{ inputs, ... }:
{
  den.aspects.devbox.nixos =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      # comin makes its socket world-writable, and the socket can suspend,
      # resume, and trigger deployments. It goes in a directory that only root
      # and the comin group can enter.
      socket = "/run/comin/grpc.sock";
      upstreamConfig =
        (import "${inputs.comin}/nix/comin-config.nix" { inherit config lib pkgs; }).cominConfig;
      cominConfig = upstreamConfig // {
        grpc.unix_socket_path = socket;
        # The module always adds a testing-<hostname> branch, which anyone who
        # can push a branch could use to deploy as root. Only main deploys.
        remotes = map (
          remote: remote // { branches = { inherit (remote.branches) main; }; }
        ) upstreamConfig.remotes;
      };

      reportCheckRuns = pkgs.writeShellApplication {
        name = "comin-check-run";
        runtimeInputs = [
          pkgs.curl
          pkgs.grpcurl
          pkgs.jq
        ];
        text = ''
          comin() {
            grpcurl -plaintext -unix \
              -import-path ${inputs.comin}/pkg/protobuf -proto services.proto \
              ${socket} "protobuf.Comin/$1"
          }

          github() {
            local method=$1 path=$2
            shift 2
            # A header file keeps the token out of curl's command line.
            curl --fail --silent --show-error --retry 3 \
              --header @<(printf 'Authorization: Bearer %s\n' "$(cat /run/github-app/token)") \
              --header "Accept: application/vnd.github+json" \
              --request "$method" \
              "https://api.github.com/repos/axolotlcloud/infrastructure/$path" "$@"
          }

          # The last run sent for each commit, to skip repeats.
          declare -A sent

          set_run() {
            local sha=$1 run=$2 existing
            [ "''${sent[$sha]:-}" = "$run" ] && return
            existing=$(
              github GET "commits/$sha/check-runs?check_name=comin%20%2F%20devbox" |
                jq -c '.check_runs[0] // empty | {id, status}'
            )
            # Update the commit's run, unless it's finished and comin has started
            # over (a redeploy), which gets a new run.
            if [ -n "$existing" ] &&
              { [ "$(jq -r .status <<<"$existing")" != completed ] ||
                [ "$(jq -r .status <<<"$run")" = completed ]; }; then
              github PATCH "check-runs/$(jq -r .id <<<"$existing")" --data "$run" > /dev/null
            else
              jq -c --arg sha "$sha" '. + {name: "comin / devbox", head_sha: $sha}' <<<"$run" |
                github POST check-runs --data @- > /dev/null
            fi
            sent[$sha]=$run
          }

          update() {
            while read -r line; do
              set_run "$(jq -r .sha <<<"$line")" "$(jq -c .run <<<"$line")" || true
            done < <(comin GetState | jq -c -f ${./comin-check-run.jq})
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

      # The module has no socket option, so this runs comin with its own config
      # plus the socket path.
      systemd.services.comin.serviceConfig.ExecStart =
        lib.mkForce "${lib.getExe config.services.comin.package} run --config ${
          (pkgs.formats.yaml { }).generate "comin.yaml" cominConfig
        }";

      users.groups.comin = { };
      systemd.tmpfiles.rules = [
        "d /run/comin 0750 root comin -"
        # comin's CLI only knows the old path.
        "L+ /var/lib/comin/grpc.sock - - - - ${socket}"
      ];

      systemd.services.comin-check-run = {
        description = "Report comin's progress as GitHub check runs";
        wantedBy = [ "multi-user.target" ];
        wants = [ "network-online.target" ];
        after = [
          "comin.service"
          "network-online.target"
        ];
        serviceConfig = {
          ExecStart = lib.getExe reportCheckRuns;
          Restart = "always";
          RestartSec = 10;
          # The comin group can use comin's socket, and the users group can read
          # the token.
          DynamicUser = true;
          SupplementaryGroups = [
            "comin"
            "users"
          ];
        };
      };
    };
}

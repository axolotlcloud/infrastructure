# Coding agents on the devbox, which herdr runs. From unstable: they release
# every few days. Each logs in once (credentials stay in ~ on /home), except
# Copilot, which reads a token that copilot-login saves.
{ den, ... }:
{
  den.aspects.devbox = {
    includes = [
      (den.batteries.unfree [
        "antigravity-cli"
        "claude-code"
        "github-copilot-cli"
      ])
    ];

    # Agents fetch prebuilt binaries (language servers, MCP servers, npx
    # tools) that expect a normal Linux loader.
    nixos.programs.nix-ld.enable = true;
  };

  den.aspects.dennis.homeManager =
    { pkgs, unstable, ... }:
    let
      # Copilot CLI's /login stores an OAuth token with the repo, gist, and
      # codespace scopes in plaintext (~/.copilot/config.json, as there's no
      # keychain here), where every agent could read it. Instead, Copilot gets
      # a fine-grained token with only the Copilot Requests permission, which
      # can do nothing but spend Copilot requests. Setting it also stops
      # Copilot from falling back to `gh auth token`, the axolotl-agent token.
      copilotTokenFile = "$HOME/.config/copilot/token";

      copilot = pkgs.writeShellScriptBin "copilot" ''
        if [ ! -s "${copilotTokenFile}" ]; then
          echo "copilot: no token saved; run copilot-login first" >&2
          exit 1
        fi
        COPILOT_GITHUB_TOKEN=$(cat "${copilotTokenFile}")
        export COPILOT_GITHUB_TOKEN
        exec ${unstable.github-copilot-cli}/bin/copilot "$@"
      '';

      # Reads the token without echoing it, so it stays out of the terminal's
      # scrollback (which agents can read with `hc read`) and shell history.
      copilot-login = pkgs.writeShellApplication {
        name = "copilot-login";
        text = ''
          token_file="${copilotTokenFile}"

          echo "Create a fine-grained token on your personal account whose only"
          echo "permission is Copilot Requests (under Account permissions):"
          echo "  https://github.com/settings/personal-access-tokens/new"
          echo
          read -rsp "Token (hidden): " token
          echo

          case "$token" in
            github_pat_*) ;;
            *)
              echo "copilot-login: expected a fine-grained token (github_pat_...); Copilot CLI ignores classic tokens" >&2
              exit 1
              ;;
          esac

          umask 077
          mkdir -p "$(dirname "$token_file")"
          printf '%s\n' "$token" >"$token_file.new"
          mv "$token_file.new" "$token_file"
          echo "Saved to $token_file. Run copilot to start it."
        '';
      };

      # Ahead of nixpkgs-unstable; drop this override once nixpkgs-unstable catches up.
      antigravity-cli = unstable.antigravity-cli.overrideAttrs {
        version = "1.5.32";
        src = pkgs.fetchurl {
          url = "https://storage.googleapis.com/antigravity-public/antigravity-cli/1.5.32-6473668667244544/linux-x64/cli_linux_x64.tar.gz";
          hash = "sha512-9q2acert9EMn6ZIzNrWZdWbSxCqWCHG33JALOP1qgIezf10qadFV74hSksdt5lXNcNDEwpyeD1WSu39olRJVRQ==";
        };
      };
    in
    {
      home.packages =
        (with unstable; [
          claude-code
          codex
          opencode
          pi-coding-agent
        ])
        ++ [
          antigravity-cli # agy
          copilot
          copilot-login
        ];
    };
}

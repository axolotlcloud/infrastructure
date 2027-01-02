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

    # Claude Code's managed settings merge with ~/.claude/settings.json (arrays
    # union), so it can keep writing model and theme there.
    nixos.environment.etc."claude-code/managed-settings.json".text = builtins.toJSON {
      permissions.allow = [
        # Lets the manager agent start agy agents, including ones that skip
        # agy's permission prompts, which the maintainer allows.
        "Bash(hc run --bg --name * agy *)"
        "Bash(hc run --bg --name * --cwd * agy * --dangerously-skip-permissions *)"
      ];
    };
  };

  den.aspects.dennis.homeManager =
    {
      pkgs,
      lib,
      unstable,
      ...
    }:
    let
      # nixos-unstable still packages 2.1.347, which doesn't recognize the
      # claude-opus-5-6 model added in 2.1.354. Override the nixpkgs package
      # manifest to the newer release.
      claude-code-wrapped = unstable.claude-code.override {
        manifest = lib.importJSON ./claude-code-manifest.json;
      };

      # Heeler's Chat finds Claude Code by its process name, which the Nix
      # wrapper's .claude-wrapped hides, so run it through a link named claude.
      claude-code = pkgs.runCommand "claude-code-${claude-code-wrapped.version}" { } ''
        mkdir -p $out/bin $out/libexec
        ln -s ${claude-code-wrapped}/bin/.claude-wrapped $out/libexec/claude
        substitute ${claude-code-wrapped}/bin/claude $out/bin/claude \
          --replace-fail ${claude-code-wrapped}/bin/.claude-wrapped $out/libexec/claude
        chmod +x $out/bin/claude
      '';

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
    in
    {
      home.packages =
        (with unstable; [
          antigravity-cli # agy
          codex
          opencode
          pi-coding-agent
        ])
        ++ [
          claude-code
          copilot
          copilot-login
        ];
    };
}

# Lets agents message the maintainer through a Discord webhook in a private
# channel. It's one-way: nothing on the devbox reads the channel, so messages
# posted there can't reach an agent as instructions.
{
  den.aspects.dennis.homeManager =
    { pkgs, ... }:
    let
      webhookFile = "$HOME/.config/discord/webhook";

      # Reads the URL without echoing it, so it stays out of the terminal's
      # scrollback (which agents can read with `hc read`) and shell history.
      notify-login = pkgs.writeShellApplication {
        name = "notify-login";
        text = ''
          webhook_file="${webhookFile}"

          echo "Create a webhook in a private Discord channel (Edit Channel >"
          echo "Integrations > Webhooks) and paste its URL."
          echo
          read -rsp "Webhook URL (hidden): " url
          echo

          if [[ ! $url =~ ^https://discord\.com/api/webhooks/[0-9]+/[A-Za-z0-9_-]+$ ]]; then
            echo "notify-login: expected https://discord.com/api/webhooks/<id>/<token>" >&2
            exit 1
          fi

          umask 077
          mkdir -p "$(dirname "$webhook_file")"
          rm -f "$webhook_file.new"
          printf '%s\n' "$url" >"$webhook_file.new"
          mv "$webhook_file.new" "$webhook_file"
          echo "Saved to $webhook_file. Test it with: notify 'hello'"
        '';
      };

      # notify <message>, or the message on stdin. Mentions are disabled, so a
      # message can't ping @everyone or a role.
      notify = pkgs.writeShellApplication {
        name = "notify";
        runtimeInputs = [
          pkgs.curl
          pkgs.jq
        ];
        text = ''
          webhook_file="${webhookFile}"
          if [ ! -r "$webhook_file" ] || [ ! -s "$webhook_file" ]; then
            echo "notify: no webhook saved; the maintainer runs notify-login first" >&2
            exit 1
          fi

          if [ $# -gt 0 ]; then
            message="$*"
          elif [ ! -t 0 ]; then
            message=$(cat)
          else
            message=""
          fi
          if [ -z "''${message//[[:space:]]/}" ]; then
            echo "usage: notify <message>, or pipe the message on stdin" >&2
            exit 2
          fi

          url=$(<"$webhook_file")

          # Discord rejects content over 2,000 characters.
          payload=$(jq -n --arg m "''${message:0:2000}" '{content: $m, allowed_mentions: {parse: []}}')

          # The URL goes in through a config file, not the command line, so it
          # doesn't show up in the process list.
          curl -sS --fail --retry 3 --max-time 20 \
            -K <(printf 'url = "%s"\n' "$url") \
            -H 'Content-Type: application/json' \
            --data-binary @- <<<"$payload" >/dev/null
        '';
      };
    in
    {
      home.packages = [
        notify
        notify-login
      ];
    };
}

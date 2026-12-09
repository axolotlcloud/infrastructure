# Coding agents on the devbox, which herdr runs. From unstable: they release
# every few days. Each logs in once (credentials stay in ~ on /home).
{ den, ... }:
{
  den.aspects.devbox = {
    includes = [
      (den.batteries.unfree [
        "antigravity-cli"
        "claude-code"
      ])
    ];

    # Agents fetch prebuilt binaries (language servers, MCP servers, npx
    # tools) that expect a normal Linux loader.
    nixos.programs.nix-ld.enable = true;
  };

  den.aspects.dennis.homeManager =
    { unstable, ... }:
    {
      home.packages = with unstable; [
        antigravity-cli # agy
        claude-code
        codex
        opencode
        pi-coding-agent
      ];
    };
}

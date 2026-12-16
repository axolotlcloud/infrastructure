# Prints current usage and quota limits for the AI providers configured on the
# devbox (Claude Code, Antigravity/Gemini, GitHub Copilot, and OpenCode Go).
{ ... }:
let
  mkAiUsage =
    pkgs:
    pkgs.writers.writePython3Bin "ai-usage" {
      doCheck = false;
    } (builtins.readFile ./ai-usage.py);
in
{
  perSystem =
    { pkgs, ... }:
    {
      packages.ai-usage = mkAiUsage pkgs;
    };

  den.aspects.dennis.homeManager =
    { pkgs, ... }:
    {
      home.packages = [ (mkAiUsage pkgs) ];
    };
}

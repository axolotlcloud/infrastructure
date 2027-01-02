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
      { lib, pkgs, ... }:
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

        home.file = {
          # ~/chat is where general conversations start, away from any repo.
          # AGENTS.md is read by agy, codex, copilot, opencode, and pi; Claude
          # Code reads CLAUDE.md, which imports it.
          "chat/AGENTS.md".text = ''
            # Chats

            This directory is for general conversations, not a project.

            - If you create files, put them in a new folder here named with today's date and the topic, like `2026-12-09-talos-kms/`.
            - Don't change repositories under `~/code` or use GitHub unless asked to.
          '';
          "chat/CLAUDE.md".text = ''
            @AGENTS.md
          '';
        }
        # What every agent should know about this machine, wherever it runs.
        # The same text goes where each agent looks for user-wide instructions.
        //
          lib.genAttrs
            [
              ".claude/CLAUDE.md"
              ".codex/AGENTS.md"
              ".config/opencode/AGENTS.md"
              ".copilot/copilot-instructions.md"
              ".gemini/AGENTS.md"
              ".pi/agent/AGENTS.md"
            ]
            (_: {
              text = ''
                # Devbox

                You're on the devbox, a NixOS VM on the Axolotl Cloud Kubernetes Cluster.

                - Repositories live in `~/code/<owner>/<repo>`. When several agents work in one repository, each uses its own git worktree.
                - You commit as the axolotl-agent bot. Push a branch and open a pull request instead of pushing to the default branch.
                - All of Axolotl Cloud is declared in the axolotlcloud/infrastructure repository: networking (`network/`), Talos (`talos/`), Kubernetes (`kubernetes/`), and this VM (`nixos/`).
                - There's no sudo. This VM's packages and services come from that repository's `nixos/`, so propose changes there as a pull request.
                - `/tmp` is a local SSD, wiped when the VM restarts. `/` and `/home` are hard drives over the network.
                - After stopping a test run, check that no test servers (such as envtest's kube-apiserver and etcd) are left running.
                - The KVMs on the out-of-band management VLAN are off-limits to agents; never connect to them or scan that network.
                - kubectl uses a read-only account that can't read Secrets, so you can seal secrets with `kubeseal` but not unseal them.
                - The one write it has: refresh an Argo CD app after a merge, without a grant, with `kubectl -n argocd annotate applications.argoproj.io <app> argocd.argoproj.io/refresh=normal --overwrite`.
                - For more cluster access, use jita (`jita grants` lists grants, durations, and whether each needs a target namespace): `jita run <grant> [namespace] <duration> "<reason>" -- <cmd>` for one command (it releases automatically), or `jita request` with the same arguments and `jita release <request>` as soon as you're done. Ask for the narrowest grant and shortest duration that does the job, with a specific reason; the user approves each request on their phone. If no grant fits a recurring need without being broader than it, suggest a new grant to the user instead of requesting a broader one.
                - jita grant reach: no namespaced grant reaches namespaces labeled `jita.axolotl.cloud/protected`; `namespace-admin` (which needs a fresh sign-in, like `node-maintainer` and `cluster-admin`) also reaches `kube-system` and namespaces labeled `jita.axolotl.cloud/sensitive`, which the other grants skip. See the labels with `kubectl get namespaces -L jita.axolotl.cloud/protected,jita.axolotl.cloud/sensitive`; the catalog itself is `kubectl get accesscatalog default -o yaml`. To verify a `pod-exec` grant, run `kubectl auth can-i get pods --subresource=exec -n <namespace>` (WebSocket exec authorizes as `get`, and `pods/exec` checks a pod named `exec`).
                - Prometheus and Loki are reachable read-only through `kubectl get --raw` at `/api/v1/namespaces/monitoring/services/http:prometheus-k8s:web/proxy/...` and `/api/v1/namespaces/loki/services/http:loki-gateway:http-metrics/proxy/...`.
                - You run in herdr: the user can watch and take over your terminal from the Herdr app on their desktop, iPhone, and iPad. `hc` controls it; read `hc --skill` before using it.
                - Hand real units of work to other agents with `hc run --bg`, each in its own worktree. Keep built-in subagents for quick read-only lookups.
                - Pick a model for each delegated agent:
                  - Gemini 4 Neon in `agy` (Antigravity) for most work and reviews, and always for security-sensitive changes (access control, network policy, secrets).
                  - DeepSeek V4.1 Flash in pi for well-scoped work that's easy to check, such as small fixes, version bumps, tests, docs, research, surveys, and post-sync checks: `hc run --bg --name <name> --cwd <worktree> pi --model opencode-go/deepseek-v4.1-flash "<task>"`. Don't use other OpenCode models; they use up its quota many times faster.
                  - Claude (the `claude` CLI, or Claude in `agy` on its own smaller quota) for important reviews and work that needs it.
                  - A reviewer is always a different model than the author.
                - Use the AI quotas well. `ai-usage` shows each plan's windows, how much is used, and when each resets. Check it before starting agents.
                  - Unused quota is lost at each reset, so spend what resets soonest first. If a weekly or monthly window is used less than the share of it that has passed, add agents on that plan.
                  - Each plan's 5-hour window caps how many agents can run at once. Spread a weekly quota over several 5-hour windows, and stop adding agents on a plan when its 5-hour window passes about 70%.
                  - Claude Code sessions and Claude CLI agents share one Claude plan. Keep its 5-hour window under about 70% so the session the user talks to isn't cut off.
                  - Copilot bills extra money per use. Use it only when no other plan can do the job, for example when a reviewer must differ from both Claude and Gemini.
                - `agy` prompts to trust any folder not listed verbatim in `~/.gemini/antigravity-cli/settings.json` under `trustedWorkspaces`. Before starting an `agy` agent in a new worktree, add that exact path; listing a parent folder doesn't count.
                - A permission prompt stalls an unattended agent until the user answers it on their phone, so avoid the ones that are easy to avoid:
                  - `agy` also asks before editing any file outside the folder it started in. Start an agent in the folder it will change, and have it write its report and notes there too, or start it in `~/chat` if its only output is a report there.
                  - Run deletes, pushes, and `hc send` as commands of their own. Chained with anything else, the whole chain needs approval.
                  - Never delete through a variable such as `rm -rf "$HOME"`, even after reassigning it: Claude Code blocks it as a delete of the home folder. Delete literal paths or ones from `mktemp -d`, and to test with another home, set `HOME` for that one command only.
                  - Add commits to a pushed branch instead of rewriting it, since every force-push asks. Rebase only to resolve a conflict or when the task asks for it.
                - Reviewer prompts should state that the agent does the review itself.
                - When waiting on a merge or another agent, stay idle until messaged instead of polling in a loop; agents report back to their manager using its literal terminal ID.
                - `notify <message>` posts to the user's private Discord channel. Use it when the user may be away and something needs them now: an approval, a merge, a stop, or a long task finishing. Keep it to one or two lines, and never include a secret.
                - Agents you start stay off the user's screen, except managers that run their own agents: show each manager as soon as you start it by giving it your own `herdr.space` label (from `hc get $HC_TERMINAL_ID`). Tell the user each agent's terminal ID, and pass on any permission question it's stuck on. The Herdr app, with its layouts and mods, runs on the user's desktop, not here.
              '';
            });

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
          uv # the docs build: uvx zensical build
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

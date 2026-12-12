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
          # AGENTS.md is read by codex, opencode, and pi; Claude Code reads
          # CLAUDE.md, which imports it.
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
                - kubectl uses a read-only account that can't read Secrets, so you can seal secrets with `kubeseal` but not unseal them.
                - For more cluster access, use jita (`jita grants` lists grants, durations, and whether each needs a target namespace): `jita run <grant> [namespace] <duration> "<reason>" -- <cmd>` for one command (it releases automatically), or `jita request` with the same arguments and `jita release <request>` as soon as you're done. Ask for the narrowest grant and shortest duration that does the job, with a specific reason; the user approves each request on their phone. If no grant fits a recurring need without being broader than it, suggest a new grant to the user instead of requesting a broader one.
                - jita grant reach: `secrets-reader`, `pod-operator`, and `pod-exec` reach any namespace except `jita`, `jita-system`, `devbox`, `kube-node-lease`, `kube-public`, `kube-system`, and `jita.axolotl.cloud/sensitive` namespaces (`argocd`, `cert-manager`, `cilium-secrets`, `crossplane-system`, `external-secrets`, `istio-system`, `kubelet-serving-cert-approver`, and `kyverno`). `namespace-admin` also reaches `kube-system` and the sensitive namespaces, and `cluster-admin` is cluster-wide; both need a fresh sign-in to approve, and no namespaced grant targets `jita`, `jita-system`, `devbox`, `kube-node-lease`, or `kube-public`. To verify a `pod-exec` grant, run `kubectl auth can-i get pods --subresource=exec -n <namespace>` (WebSocket exec authorizes as `get`, and `pods/exec` checks a pod named `exec`).
                - Prometheus and Loki are reachable read-only through `kubectl get --raw` at `/api/v1/namespaces/monitoring/services/http:prometheus-k8s:web/proxy/...` and `/api/v1/namespaces/loki/services/http:loki-gateway:http-metrics/proxy/...`.
                - You run in herdr: the user can watch and take over your terminal from the Herdr app on their desktop, iPhone, and iPad. `hc` controls it; read `hc --skill` before using it.
                - Hand real units of work to other agents with `hc run --bg`, each in its own worktree. Keep built-in subagents for quick read-only lookups.
                - Agents you start stay off the user's screen. Tell the user each one's terminal ID, and pass on any permission question it's stuck on. To show one, give it your own `herdr.space` label (from `hc get $HC_TERMINAL_ID`). The Herdr app, with its layouts and mods, runs on the user's desktop, not here.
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

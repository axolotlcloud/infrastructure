# Axolotl Cloud infrastructure

This repository declares all of Axolotl Cloud. It's public, and merging to `main` deploys it.

- `kubernetes/`: Argo CD apps. `kubernetes/projects/root/bootstrap/applicationset.yaml` turns every directory in `kubernetes/projects/{core,apps}/` into an app, named after the directory, that syncs automatically on merge.
- `talos/`: patches for the Talos machine configs of the three nodes.
- `network/`: OpenTofu for the MikroTik router and switch. Only maintainers run `tofu apply`.
- `nixos/`: the devbox VM's NixOS config. comin deploys it within about a minute of a merge.
- `ansible/`: the printer's AirPrint bridge.
- `docs/`: the docs site at docs.axolotl.cloud, built with Zensical.

## Secrets

- `talos/secrets.yaml` and `network/terraform.tfvars` are encrypted with git-crypt. Don't read, print, or change them, and don't grep or cat a glob that can match them, such as `talos/*.yaml`.
- Secrets in Kubernetes are SealedSecrets (`sealedsecret.yaml` or `<name>.sealedsecret.yaml`), sealed with `kubeseal` against the cluster's controller. Never commit a plaintext secret or print a secret's value.
- Pipe generated values, such as passwords and keys, straight into `kubeseal` without printing them. For credentials from elsewhere, such as API keys or OAuth client secrets, write the manifest and leave the `kubeseal` command for the user to run.

## Kubernetes conventions

- Each app is a Kustomize directory. Charts go in `helmCharts:` blocks.
- A new app gets a `namespace.yaml` named after the app and labeled `istio.io/dataplane-mode: ambient`. KubeVirt and CDI are deliberately outside the mesh.
- Routes are HTTPRoutes on the `axolotl` gateway (public, through Cloudflare) or `axolotl-internal` (LAN and Cloudflare One). The service table in `kubernetes/README.md` lists every hostname.
- Containers set no CPU limit, and their memory request equals their memory limit.
- kubectl on the devbox is read-only. For more access, check `jita grants` and use `jita run <grant> [namespace] <duration> "<reason>" -- <cmd>` (releases automatically) or `jita request` followed by `jita release <request>` as soon as you're done. Ask for the narrowest grant and shortest duration needed, with a specific reason; the user approves requests on their phone. If no grant fits a recurring need without being broader than it, suggest a new grant instead of requesting a broader one. `secrets-reader`, `pod-operator`, and `pod-exec` skip `jita`, `jita-system`, `devbox`, `kube-node-lease`, `kube-public`, `kube-system`, and `jita.axolotl.cloud/sensitive` namespaces (`argocd`, `cert-manager`, `cilium-secrets`, `crossplane-system`, `external-secrets`, `istio-system`, `kubelet-serving-cert-approver`, and `kyverno`); `namespace-admin` also reaches `kube-system` and the sensitive namespaces, and `cluster-admin` is cluster-wide (both need a fresh sign-in, and no namespaced grant targets `jita`, `jita-system`, `devbox`, `kube-node-lease`, or `kube-public`). To verify a `pod-exec` grant, run `kubectl auth can-i get pods --subresource=exec -n <namespace>` (WebSocket exec authorizes as `get`, and `pods/exec` checks a pod named `exec`). The grants are defined in `kubernetes/projects/core/jita/accesscatalog.clusterpolicy.yaml`.
- The `kubernetes-apps` hook builds the apps a change affects with `kustomize build --enable-helm --load-restrictor LoadRestrictionsNone`, the options Argo CD uses, with the Kustomize and Helm versions Argo CD ships, and validates them with kubeconform.

## Checking changes

prek runs the repository's checks, defined in `prek.toml`. CI runs the same hooks on the files a pull request changes, one job per hook group.

- Run `prek install` once per clone; worktrees share it. Commits then run the hooks on the staged files, and only the hooks that concern them.
- `prek run` checks the staged files without committing, `prek run --all-files` checks everything, and `prek run <hook id>` runs one hook.
- The hooks get their tools from the `nixos/` flake (`nixos/modules/checks.nix`), built on first use, so nothing else needs installing. `nix develop ./nixos` gives a shell with the same tools.
- The treefmt hook formats staged files, which fails the commit; review and stage the changes, then commit again. `nix fmt` from `nixos/` formats the whole repository. Exclusions are in `nixos/modules/treefmt.nix`.
- The other hooks build the devbox, build and validate the affected Kubernetes apps, validate `network/`, build the docs, lint shell scripts and workflows, scan for secrets with gitleaks, reject plaintext Kubernetes Secrets, and check that the git-crypt files are encrypted.

## Writing

- Commits use Conventional Commits in lowercase: `type(scope): subject`, where the scope is the app or component, for example `fix(opencloud): ...` or `chore(rook-ceph): bump to v1.17.8`.
- Docs, comments, and commit messages use American English and the Oxford comma, in a plain, matter-of-fact voice. Match the existing pages, such as `docs/kubernetes/networking.md`.
- YAML files end in `.yaml`, not `.yml`.

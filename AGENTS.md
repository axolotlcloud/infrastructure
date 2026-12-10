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
- kubectl on the devbox is read-only. For more access, ask the user for a jita grant and state the role, namespace, duration, and reason, then tell the user when you're done. The roles are defined in `kubernetes/projects/core/jita/clusterroles.yaml` and `scripts/grant`.
- Check a change with `kustomize build --enable-helm --load-restrictor LoadRestrictionsNone <app dir>`, the options Argo CD uses. Tools that aren't installed can come from `nix shell`, for example `nix shell nixpkgs#kustomize nixpkgs#kubernetes-helm`.

## Checking other changes

- Formatting: run `nix fmt` from `nixos/` after any change. It formats the whole repository with treefmt (nixfmt, yamlfmt, shfmt, `tofu fmt`, and mdformat outside `docs/`), and CI fails pull requests that aren't formatted. Exclusions are in `nixos/modules/treefmt.nix`.
- `nixos/`: `nix build .#nixosConfigurations.devbox.config.system.build.toplevel` from `nixos/`.
- `network/`: `tofu validate` (after `tofu init -backend=false`).
- `docs/`: `uvx zensical build`.

## Writing

- Commits use Conventional Commits in lowercase: `type(scope): subject`, where the scope is the app or component, for example `fix(opencloud): ...` or `chore(rook-ceph): bump to v1.17.8`.
- Docs, comments, and commit messages use American English and the Oxford comma, in a plain, matter-of-fact voice. Match the existing pages, such as `docs/kubernetes/networking.md`.
- YAML files end in `.yaml`, not `.yml`.

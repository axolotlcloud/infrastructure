#!/usr/bin/env bash
# Runs a command with the tools from the nixos/ flake's check-tools package
# (nixos/modules/checks.nix) first on PATH. The package is built once for each
# version of nixos/ and kept as a GC root in the Git directory, which worktrees
# share. Inside the flake's devShell, CHECK_TOOLS is set and nothing is built.
# Run from the repository root.
set -euo pipefail

if [[ -z ${CHECK_TOOLS:-} ]]; then
  key=$(git ls-files -z -- nixos/flake.nix nixos/flake.lock nixos/modules |
    xargs -0 sha256sum | sha256sum | cut -c1-16)
  dir=$(git rev-parse --path-format=absolute --git-common-dir)/check-tools
  CHECK_TOOLS=$dir/$key
  if [[ ! -e $CHECK_TOOLS ]]; then
    mkdir -p "$dir"
    find "$dir" -maxdepth 1 -type l -mtime +30 -delete
    nix build --out-link "$CHECK_TOOLS" ./nixos#check-tools
  fi
  touch -h "$CHECK_TOOLS"
fi

export KUBECONFORM_KUBERNETES_SCHEMAS=${KUBECONFORM_KUBERNETES_SCHEMAS:-$CHECK_TOOLS/share/kubeconform-schemas/kubernetes}
export KUBECONFORM_CRDS_CATALOG=${KUBECONFORM_CRDS_CATALOG:-$CHECK_TOOLS/share/kubeconform-schemas/crds-catalog}
PATH=$CHECK_TOOLS/bin:$PATH exec "$@"

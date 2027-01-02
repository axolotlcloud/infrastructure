#!/usr/bin/env bash
# Runs a command with the tools from the nixos/ flake's check-tools package
# (nixos/modules/checks.nix) first on PATH. With --kubeconform-schemas, also
# realizes kubeconform-schemas and exports KUBECONFORM_KUBERNETES_SCHEMAS and
# KUBECONFORM_CRDS_CATALOG. Packages are built once per nixos/ revision and
# kept as GC roots in the Git directory, which worktrees share. Inside the
# flake's devShell, CHECK_TOOLS is set and check-tools is not rebuilt.
# Run from the repository root.
set -euo pipefail

schemas=0
if [[ ${1:-} == --kubeconform-schemas ]]; then
  schemas=1
  shift
fi

build_pkg() {
  local pkg=$1 key dir out
  key=$(git ls-files -z -- nixos/flake.nix nixos/flake.lock nixos/modules </dev/null |
    xargs -0 sha256sum | sha256sum | cut -c1-16)
  dir=$(git rev-parse --path-format=absolute --git-common-dir </dev/null)/$pkg
  out=$dir/$key
  if [[ ! -e $out ]]; then
    mkdir -p "$dir"
    find "$dir" -maxdepth 1 -type l -mtime +30 -delete </dev/null
    nix build --out-link "$out" "./nixos#$pkg" </dev/null >&2
  fi
  touch -h "$out"
  pkg_out=$(readlink -f "$out")
}

if [[ -z ${CHECK_TOOLS:-} ]]; then
  build_pkg check-tools
  CHECK_TOOLS=$pkg_out
fi

if ((schemas)) && [[ -z ${KUBECONFORM_KUBERNETES_SCHEMAS:-} || -z ${KUBECONFORM_CRDS_CATALOG:-} ]]; then
  build_pkg kubeconform-schemas
  export KUBECONFORM_KUBERNETES_SCHEMAS=${KUBECONFORM_KUBERNETES_SCHEMAS:-$pkg_out/kubernetes}
  export KUBECONFORM_CRDS_CATALOG=${KUBECONFORM_CRDS_CATALOG:-$pkg_out/crds-catalog}
fi

PATH=$CHECK_TOOLS/bin:$PATH exec "$@"

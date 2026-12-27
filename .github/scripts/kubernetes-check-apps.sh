#!/usr/bin/env bash
# Builds each app directory the way Argo CD does and validates the output
# with kubeconform. Reads directories from the arguments or, without
# arguments, from stdin. Run from the repository root.
set -euo pipefail

# Git exports GIT_DIR and GIT_INDEX_FILE to hooks. Without unsetting them,
# kustomize's clones of remote bases run against this repository instead.
unset GIT_DIR GIT_INDEX_FILE GIT_WORK_TREE GIT_COMMON_DIR GIT_PREFIX

# Local schema directories provided by nixos/modules/checks.nix (via the
# devShell or .github/scripts/check-tools.sh).
kubernetes_schemas=${KUBECONFORM_KUBERNETES_SCHEMAS:-}
crds_catalog=${KUBECONFORM_CRDS_CATALOG:-}
if [[ -z $kubernetes_schemas || -z $crds_catalog ]]; then
  echo "KUBECONFORM_KUBERNETES_SCHEMAS and KUBECONFORM_CRDS_CATALOG must be set (run via .github/scripts/check-tools.sh or nix develop ./nixos)." >&2
  exit 1
fi
for dir in "$kubernetes_schemas" "$crds_catalog"; do
  if [[ ! -d $dir ]]; then
    echo "kubeconform schema directory not found: $dir" >&2
    exit 1
  fi
done

if (($#)); then
  apps=("$@")
else
  mapfile -t apps
fi

out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT

checked=0
failed=()
for app in "${apps[@]}"; do
  [[ -n $app ]] || continue
  checked=$((checked + 1))
  echo "$app"
  manifest="$out/manifest.yaml"
  if ! kustomize build --enable-helm --load-restrictor LoadRestrictionsNone \
    "$app" >"$manifest"; then
    echo "kustomize build failed: $app"
    failed+=("$app")
    continue
  fi
  # Core schemas come from yannh/kubernetes-json-schema and CRD schemas come
  # from datreeio/CRDs-catalog, both pinned in nixos/modules/checks.nix. Kinds
  # absent from either set are skipped, as are kinds whose catalog schemas drop
  # nullable fields and unknown fields that the cluster's CRDs allow.
  if ! kubeconform -strict -summary -output text \
    -skip SealedSecret,CephCluster,CephObjectStore \
    -schema-location "$kubernetes_schemas/{{.ResourceKind}}{{.KindSuffix}}.json" \
    -schema-location "$crds_catalog/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" \
    -ignore-missing-schemas \
    "$manifest"; then
    echo "kubeconform failed: $app"
    failed+=("$app")
    continue
  fi
done

if ((${#failed[@]})); then
  echo "Failed apps:"
  printf '  %s\n' "${failed[@]}"
  exit 1
fi
echo "Checked $checked apps."

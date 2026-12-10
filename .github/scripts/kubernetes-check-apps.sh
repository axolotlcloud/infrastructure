#!/usr/bin/env bash
# Builds each app directory the way Argo CD does and validates the output
# with kubeconform. Reads directories from the arguments or, without
# arguments, from stdin. Run from the repository root.
set -euo pipefail

# The cluster's Kubernetes version. Update it with Talos upgrades.
kubernetes_version=1.33.2
crds_catalog_ref=04af58d740718c4dc719441bf39fb284c784f4a8
# Schemas are pinned by the versions above, so the cache never goes stale.
cache=${XDG_CACHE_HOME:-$HOME/.cache}/axolotlcloud/kubeconform

if (($#)); then
  apps=("$@")
else
  mapfile -t apps
fi

out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
mkdir -p "$cache"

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
  # CRD kinds come from the datreeio CRDs-catalog. Kinds it lacks are skipped,
  # as are kinds whose catalog schemas drop nullable fields and unknown fields
  # that the cluster's CRDs allow.
  if ! kubeconform -strict -summary -output text \
    -kubernetes-version "$kubernetes_version" \
    -skip SealedSecret,CephCluster,CephObjectStore \
    -schema-location default \
    -schema-location "https://raw.githubusercontent.com/datreeio/CRDs-catalog/$crds_catalog_ref/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" \
    -ignore-missing-schemas \
    -cache "$cache" \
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

#!/usr/bin/env bash
# Builds each app directory the way Argo CD does and validates the output
# with kubeconform. Reads directories from the arguments or, without
# arguments, from stdin. Run from the repository root.
set -euo pipefail

: "${KUBERNETES_VERSION:?}" "${CRDS_CATALOG_REF:?}"

if (($#)); then
  apps=("$@")
else
  mapfile -t apps
fi

out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
mkdir -p "$out/cache"

failed=()
for app in "${apps[@]}"; do
  [[ -n $app ]] || continue
  echo "::group::$app"
  manifest="$out/manifest.yaml"
  if ! kustomize build --enable-helm --load-restrictor LoadRestrictionsNone \
    "$app" >"$manifest"; then
    echo "::endgroup::"
    echo "::error title=kustomize build failed::$app"
    failed+=("$app")
    continue
  fi
  # CRD kinds come from the datreeio CRDs-catalog. Kinds it lacks are skipped,
  # as are kinds whose catalog schemas drop nullable fields and unknown fields
  # that the cluster's CRDs allow.
  if ! kubeconform -strict -summary -output text \
    -kubernetes-version "$KUBERNETES_VERSION" \
    -skip SealedSecret,CephCluster,CephObjectStore \
    -schema-location default \
    -schema-location "https://raw.githubusercontent.com/datreeio/CRDs-catalog/$CRDS_CATALOG_REF/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" \
    -ignore-missing-schemas \
    -cache "$out/cache" \
    "$manifest"; then
    echo "::endgroup::"
    echo "::error title=kubeconform failed::$app"
    failed+=("$app")
    continue
  fi
  echo "::endgroup::"
done

if ((${#failed[@]})); then
  echo "Failed apps:"
  printf '  %s\n' "${failed[@]}"
  exit 1
fi

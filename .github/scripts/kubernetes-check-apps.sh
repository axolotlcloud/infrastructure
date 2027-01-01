#!/usr/bin/env bash
# Builds each app directory the way Argo CD does, but from prefetched remote
# bases and charts (kubernetes-sources.py), and validates the output with
# kubeconform. Reads directories from the arguments or, without arguments, from
# stdin. Run from the repository root.
set -euo pipefail

# Git exports GIT_DIR and GIT_INDEX_FILE to hooks. Without unsetting them,
# kustomize's clones of remote bases run against this repository instead.
unset GIT_DIR GIT_INDEX_FILE GIT_WORK_TREE GIT_COMMON_DIR GIT_PREFIX

missing_vars=()
[[ -n ${KUBECONFORM_KUBERNETES_SCHEMAS:-} ]] || missing_vars+=(KUBECONFORM_KUBERNETES_SCHEMAS)
[[ -n ${KUBECONFORM_CRDS_CATALOG:-} ]] || missing_vars+=(KUBECONFORM_CRDS_CATALOG)
if ((${#missing_vars[@]})); then
  echo "missing required environment variable(s): ${missing_vars[*]} (run via .github/scripts/check-tools.sh --kubeconform-schemas)" >&2
  exit 1
fi

kubernetes_schemas=$KUBECONFORM_KUBERNETES_SCHEMAS
crds_catalog=$KUBECONFORM_CRDS_CATALOG
missing_dirs=()
for dir in "$kubernetes_schemas" "$crds_catalog"; do
  [[ -d $dir ]] || missing_dirs+=("$dir")
done
if ((${#missing_dirs[@]})); then
  printf 'kubeconform schema directory not found: %s\n' "${missing_dirs[@]}" >&2
  exit 1
fi

is_builtin_group() {
  case $1 in
    '' | admissionregistration.k8s.io | apiextensions.k8s.io | apiregistration.k8s.io | \
      authentication.k8s.io | authorization.k8s.io | certificates.k8s.io | \
      coordination.k8s.io | discovery.k8s.io | events.k8s.io | \
      flowcontrol.apiserver.k8s.io | internal.apiserver.k8s.io | networking.k8s.io | \
      node.k8s.io | rbac.authorization.k8s.io | resource.k8s.io | scheduling.k8s.io | \
      storage.k8s.io | storagemigration.k8s.io)
      return 0
      ;;
  esac
  [[ $1 != *.* ]]
}

# Non-built-in API groups absent from datreeio/CRDs-catalog.
is_allowlisted_group() {
  case $1 in
    jita.axolotl.cloud | kustomize.axolotl.cloud | \
      azuread.upbound.io | *.azuread.upbound.io | \
      controller.config.cert-manager.io)
      return 0
      ;;
  esac
  return 1
}

check_crd_groups() {
  local app=$1 manifest=$2 apis api group
  local -A missing=()
  apis=$(yq -N -r 'select(. != null) | (if .kind == "List" then (.items // [])[] else . end) | .apiVersion // ""' "$manifest") || return 1
  while IFS= read -r api; do
    [[ $api == */* ]] || continue
    group=${api%%/*}
    is_builtin_group "$group" && continue
    [[ -d $crds_catalog/$group ]] && continue
    is_allowlisted_group "$group" && continue
    missing[$group]=1
  done <<<"$apis"
  if ((${#missing[@]})); then
    local groups
    mapfile -t groups < <(printf '%s\n' "${!missing[@]}" | sort)
    printf 'missing CRD schema group(s) for %s: %s\n' "$app" "${groups[*]}" >&2
    echo "Add cataloged groups to crdsCatalog.sparseCheckout in nixos/modules/checks.nix, or allowlist uncataloged groups in .github/scripts/kubernetes-check-apps.sh." >&2
    return 1
  fi
}

if (($#)); then
  apps=("$@")
else
  mapfile -t apps
fi

out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT

tree=$out/tree
if ((${#apps[@]})); then
  mkdir "$tree"
  cp -R kubernetes "$tree/"
  .github/scripts/kubernetes-sources.py link "$tree" "${apps[@]}"
fi

# Fail on any source that isn't prefetched instead of downloading it.
export HTTPS_PROXY=http://127.0.0.1:1 HTTP_PROXY=http://127.0.0.1:1 NO_PROXY=
export https_proxy=$HTTPS_PROXY http_proxy=$HTTP_PROXY no_proxy=
export GIT_ALLOW_PROTOCOL=file

checked=0
failed=()
for app in "${apps[@]}"; do
  [[ -n $app ]] || continue
  checked=$((checked + 1))
  echo "$app"
  manifest="$out/manifest.yaml"
  if ! kustomize build --enable-helm --load-restrictor LoadRestrictionsNone \
    "$tree/$app" >"$manifest"; then
    echo "kustomize build failed: $app"
    failed+=("$app")
    continue
  fi
  app_failed=0
  if ! check_crd_groups "$app" "$manifest"; then
    app_failed=1
  fi
  # Kinds absent from the pinned schemas are skipped, as are kinds whose
  # catalog schemas drop nullable or unknown fields the cluster's CRDs allow.
  if ! kubeconform -strict -summary -output text \
    -skip SealedSecret,CephCluster,CephObjectStore \
    -schema-location "$kubernetes_schemas/{{.ResourceKind}}{{.KindSuffix}}.json" \
    -schema-location "$crds_catalog/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" \
    -ignore-missing-schemas \
    "$manifest"; then
    echo "kubeconform failed: $app"
    app_failed=1
  fi
  if ((app_failed)); then
    failed+=("$app")
  fi
done

if ((${#failed[@]})); then
  echo "Failed apps:"
  printf '  %s\n' "${failed[@]}"
  exit 1
fi
echo "Checked $checked apps."

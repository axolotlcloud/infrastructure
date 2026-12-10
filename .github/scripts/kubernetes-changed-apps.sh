#!/usr/bin/env bash
# Prints the app directories (kubernetes/projects/*/*) affected by the changes
# between BASE and HEAD, one per line. Run from the repository root.
set -euo pipefail

base=${1:?usage: $0 BASE}

mapfile -t changed < <(git diff --name-only --no-renames "$base" HEAD)
mapfile -t apps < <(find kubernetes/projects -mindepth 2 -maxdepth 2 -type d | sort)

# Changes to the checks themselves affect every app.
for path in "${changed[@]}"; do
  case $path in
    .github/workflows/checks.yaml | .github/scripts/kubernetes-*)
      printf '%s\n' "${apps[@]}"
      exit 0
      ;;
  esac
done

# Prints "<app> <path>" for each ../ reference in an app's manifests, such as
# a patch in kubernetes/common/.
references() {
  local app match file ref
  for app in "${apps[@]}"; do
    grep -rIoE --include='*.yaml' --include='*.yml' \
      '(^|[[:space:]:-])\.\./[^[:space:]"'\'',]*' "$app" |
      while IFS= read -r match; do
        file=${match%%:*}
        ref=${match#*:}
        ref=${ref#"${ref%%../*}"}
        printf '%s %s\n' "$app" \
          "$(realpath -m --relative-to=. "$(dirname "$file")/$ref")"
      done || true
  done
}

declare -A affected=()
refs=
refs_loaded=

for path in "${changed[@]}"; do
  if [[ $path =~ ^(kubernetes/projects/[^/]+/[^/]+)/ ]]; then
    app=${BASH_REMATCH[1]}
    if [[ -d $app ]]; then affected[$app]=1; fi
  elif [[ $path == kubernetes/* ]]; then
    if [[ -z $refs_loaded ]]; then
      refs=$(references)
      refs_loaded=1
    fi
    while read -r app ref; do
      [[ -n $app ]] || continue
      if [[ $path == "$ref" || $path == "$ref"/* ]]; then
        affected[$app]=1
      fi
    done <<<"$refs"
  fi
done

if ((${#affected[@]})); then
  printf '%s\n' "${!affected[@]}" | sort
fi

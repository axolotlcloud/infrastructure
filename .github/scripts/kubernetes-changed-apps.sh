#!/usr/bin/env bash
# Prints the app directories (kubernetes/projects/*/*) affected by a set of
# changed files, one per line. Takes the files after --files, or a base ref to
# compare with HEAD. Run from the repository root.
set -euo pipefail

case ${1-} in
  --files)
    shift
    changed=("$@")
    ;;
  -* | '')
    echo "usage: $0 BASE | --files [FILE...]" >&2
    exit 2
    ;;
  *)
    mapfile -t changed < <(git diff --name-only --no-renames "$1" HEAD)
    ;;
esac

mapfile -t apps < <(find kubernetes/projects -mindepth 2 -maxdepth 2 -type d | sort)

# checks.nix rejects lock files anywhere but in an app's own directory.
for path in "${changed[@]}"; do
  if [[ (-e $path || -L $path) && $path == kubernetes/projects/*sources.lock.json &&
    ! $path =~ ^kubernetes/projects/[^/]+/[^/]+/sources\.lock\.json$ ]]; then
    echo "Unexpected lock file path: $path" >&2
    exit 1
  fi
done

# Changes to the checks themselves affect every app.
for path in "${changed[@]}"; do
  case $path in
    .github/scripts/kubernetes-*)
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

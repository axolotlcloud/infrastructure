#!/usr/bin/env bash
# Scans the given files for secrets with gitleaks and .gitleaks.toml, with
# matches redacted. Run from the repository root.
set -euo pipefail

root=$PWD
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# gitleaks scans one directory, so copy the files into one.
for path in "$@"; do
  case $path in
    talos/secrets.yaml | network/terraform.tfvars) continue ;;
  esac
  if [[ -f $path ]]; then cp -P --parents -- "$path" "$tmp"; fi
done

cd "$tmp"
gitleaks dir --config "$root/.gitleaks.toml" --no-banner --no-color \
  --redact --verbose --log-level warn .

#!/usr/bin/env bash
# Validates the OpenTofu configuration in network/. It copies the tracked
# files except variable files to a temporary directory, so tofu never loads
# terraform.tfvars. Run from the repository root.
set -euo pipefail

unset TF_CLI_ARGS TF_CLI_ARGS_init TF_CLI_ARGS_validate
export TF_IN_AUTOMATION=1
export TF_PLUGIN_CACHE_DIR=${XDG_CACHE_HOME:-$HOME/.cache}/axolotlcloud/tofu-plugins
mkdir -p "$TF_PLUGIN_CACHE_DIR"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

git ls-files -z -- network | grep -zvE '\.tfvars(\.json)?$' |
  xargs -0 cp -P --parents -t "$tmp" --

cd "$tmp/network"
tofu init -backend=false -input=false -lockfile=readonly -no-color >/dev/null
tofu validate -no-color

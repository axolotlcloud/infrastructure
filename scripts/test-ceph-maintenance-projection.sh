#!/usr/bin/env bash
# Regression test for the ceph-maintenance-0 entrypoint's projected Secret and
# ConfigMap handling. Extracts the container command from ceph-maintenance.yaml,
# runs it against synthetic AtomicWriter-style symlink trees, and moves each
# ..data symlink during startup as well as after startup. Verifies that
# ceph.conf and the keyring converge to the current projections and that the
# keyring keeps mode 0600.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
manifest="$repo_root/kubernetes/projects/core/rook-ceph/ceph-maintenance.yaml"

yq_cmd() {
  "$repo_root/.github/scripts/check-tools.sh" yq "$@"
}

command_script=$(yq_cmd eval \
  'select(.kind == "StatefulSet" and .metadata.name == "ceph-maintenance") | .spec.template.spec.containers[0].command[4]' \
  "$manifest")
if [[ -z $command_script || $command_script == "null" ]]; then
  echo "FAIL: could not extract the ceph-maintenance entrypoint from $manifest" >&2
  exit 1
fi

workdir=$(mktemp -d "${TMPDIR:-/tmp}/ceph-projection-test.XXXXXX")
ceph_dir="$workdir/etc-ceph"
mon_dir="$workdir/etc-rook"
secret_dir="$workdir/var-lib-rook-ceph-client"
entrypoint="$workdir/entrypoint.sh"
entry_pid=""

cleanup() {
  local rc=$?
  if [[ -n $entry_pid ]] && kill -0 "$entry_pid" 2>/dev/null; then
    kill "$entry_pid" 2>/dev/null || true
    wait "$entry_pid" 2>/dev/null || true
  fi
  rm -rf "$workdir"
  exit "$rc"
}
trap cleanup EXIT

mkdir -p "$ceph_dir" "$mon_dir" "$secret_dir" "$workdir/bin"

sed \
  -e "s|/etc/ceph|${ceph_dir}|g" \
  -e "s|/etc/rook|${mon_dir}|g" \
  -e "s|/var/lib/rook-ceph-client|${secret_dir}|g" \
  <<<"$command_script" >"$entrypoint"
chmod 0755 "$entrypoint"

readonly secret_v1="..2026_12_21_00_00_00.v1"
readonly secret_v2="..2026_12_21_00_00_00.v2"
readonly secret_v3="..2026_12_21_00_00_00.v3"
readonly mon_v1="..2026_12_21_00_00_00.v1"
readonly mon_v2="..2026_12_21_00_00_00.v2"
readonly mon_v3="..2026_12_21_00_00_00.v3"
readonly key_v1="initial-secret-v1"
readonly key_v2="startup-secret-v2"
readonly key_v3="poll-secret-v3"
readonly mon_v2_hosts="10.0.0.11:6789 10.0.0.12:6789"
readonly mon_v3_hosts="10.0.0.21:6789 10.0.0.22:6789"

make_version() {
  local dir=$1 name=$2 version=$3 content=$4
  mkdir -p "${dir}/${version}"
  printf '%s' "$content" >"${dir}/${version}/${name}"
}

publish_version() {
  local dir=$1 version=$2
  ln -sfn "$version" "${dir}/..data.tmp"
  mv -Tf "${dir}/..data.tmp" "${dir}/..data"
}

ensure_projection_link() {
  local dir=$1 name=$2
  [[ -L ${dir}/${name} ]] || ln -s "..data/${name}" "${dir}/${name}"
}

make_version "$secret_dir" secret.keyring "$secret_v1" "$key_v1"
make_version "$secret_dir" secret.keyring "$secret_v2" "$key_v2"
ensure_projection_link "$secret_dir" secret.keyring
publish_version "$secret_dir" "$secret_v1"

make_version "$mon_dir" mon-endpoints "$mon_v1" \
  "a=10.0.0.1:6789 b=10.0.0.2:6789"
make_version "$mon_dir" mon-endpoints "$mon_v2" \
  "a=10.0.0.11:6789 b=10.0.0.12:6789"
ensure_projection_link "$mon_dir" mon-endpoints
publish_version "$mon_dir" "$mon_v1"

startup_secret_marker="$workdir/startup-secret-switched"
startup_mon_marker="$workdir/startup-mon-switched"
real_cat=$(command -v cat)
real_sleep=$(command -v sleep)

# The first read of each projected file completes against the initial
# generation, then the ..data symlink moves before the read returns. That
# exercises the sample/read/recheck race during startup.
cat >"$workdir/bin/cat" <<EOF
#!/usr/bin/env bash
set -euo pipefail
for arg in "\$@"; do
  if [[ \$arg == "${secret_dir}/secret.keyring" && ! -e "${startup_secret_marker}" ]]; then
    status=0
    "${real_cat}" "\$@" || status=\$?
    : > "${startup_secret_marker}"
    ln -sfn "${secret_v2}" "${secret_dir}/..data.tmp"
    mv -Tf "${secret_dir}/..data.tmp" "${secret_dir}/..data"
    exit "\${status}"
  fi
  if [[ \$arg == "${mon_dir}/mon-endpoints" && ! -e "${startup_mon_marker}" ]]; then
    status=0
    "${real_cat}" "\$@" || status=\$?
    : > "${startup_mon_marker}"
    ln -sfn "${mon_v2}" "${mon_dir}/..data.tmp"
    mv -Tf "${mon_dir}/..data.tmp" "${mon_dir}/..data"
    exit "\${status}"
  fi
done
exec "${real_cat}" "\$@"
EOF
cat >"$workdir/bin/sleep" <<EOF
#!/usr/bin/env bash
exec "${real_sleep}" 0.2
EOF
chmod 0755 "$workdir/bin/cat" "$workdir/bin/sleep"

wait_for_files() {
  local expected_key=$1 expected_mon=$2 deadline=$((SECONDS + 10))
  while ((SECONDS < deadline)); do
    if [[ -s ${ceph_dir}/keyring && -s ${ceph_dir}/ceph.conf ]] &&
      grep -qF "key = ${expected_key}" "${ceph_dir}/keyring" &&
      grep -qF "mon_host = ${expected_mon}" "${ceph_dir}/ceph.conf"; then
      return 0
    fi
    if ! kill -0 "$entry_pid" 2>/dev/null; then
      echo "FAIL: entrypoint exited unexpectedly" >&2
      cat "$workdir/entrypoint.log" >&2
      return 1
    fi
    sleep 0.1
  done
  echo "FAIL: timed out waiting for key=${expected_key} and mon_host=${expected_mon}" >&2
  echo "keyring: $(cat "${ceph_dir}/keyring" 2>/dev/null || true)" >&2
  echo "ceph.conf: $(cat "${ceph_dir}/ceph.conf" 2>/dev/null || true)" >&2
  cat "$workdir/entrypoint.log" >&2
  return 1
}

check_keyring_mode() {
  local mode
  mode=$(stat -c '%a' "${ceph_dir}/keyring")
  if [[ $mode != 600 ]]; then
    echo "FAIL: keyring mode is ${mode}, expected 600" >&2
    return 1
  fi
}

PATH="$workdir/bin:$PATH" bash "$entrypoint" >"$workdir/entrypoint.log" 2>&1 &
entry_pid=$!

wait_for_files "$key_v2" "$mon_v2_hosts"
for marker in "$startup_secret_marker" "$startup_mon_marker"; do
  if [[ ! -e $marker ]]; then
    echo "FAIL: startup projection switch marker missing: $marker" >&2
    exit 1
  fi
done
check_keyring_mode

# Rotate the Secret only after startup and verify both files still converge.
make_version "$secret_dir" secret.keyring "$secret_v3" "$key_v3"
publish_version "$secret_dir" "$secret_v3"
wait_for_files "$key_v3" "$mon_v2_hosts"
check_keyring_mode

# Rotate the ConfigMap after startup and verify the final state.
make_version "$mon_dir" mon-endpoints "$mon_v3" \
  "a=10.0.0.21:6789 b=10.0.0.22:6789"
publish_version "$mon_dir" "$mon_v3"
wait_for_files "$key_v3" "$mon_v3_hosts"
check_keyring_mode

if find "$ceph_dir" -maxdepth 1 -name '*.tmp.*' | grep -q .; then
  echo "FAIL: temporary files left in ${ceph_dir}" >&2
  find "$ceph_dir" -maxdepth 1 -name '*.tmp.*' >&2
  exit 1
fi

kill "$entry_pid" 2>/dev/null || true
wait "$entry_pid" 2>/dev/null || true
entry_pid=""

echo "PASS: ceph-maintenance projection reconcile survived startup and post-startup ..data moves with 0600 keyring"

#!/usr/bin/env bash
# Reproducible verification of the mon-only CephX capabilities declared in
# kubernetes/projects/core/rook-ceph/ceph-maintenance.yaml against a local
# single-node ceph-mon and ceph-mgr instance.
#
# Usage:
#   scripts/test-ceph-maintenance-caps.sh
#
# Environment overrides:
#   CEPH_BIN  Directory containing ceph, ceph-mon, ceph-mgr, ceph-authtool,
#             and monmaptool. Auto-detected from PATH or /nix/store if unset.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
manifest="$repo_root/kubernetes/projects/core/rook-ceph/ceph-maintenance.yaml"

yq_cmd() {
  "$repo_root/.github/scripts/check-tools.sh" yq "$@"
}

find_ceph_bin() {
  if [[ -n ${CEPH_BIN:-} ]]; then
    echo "$CEPH_BIN"
    return
  fi
  if command -v ceph-mon >/dev/null 2>&1 && command -v ceph-mgr >/dev/null 2>&1; then
    dirname "$(command -v ceph-mon)"
    return
  fi
  local candidate
  for candidate in /nix/store/*-ceph-*/bin; do
    if [[ -x $candidate/ceph-mon && -x $candidate/ceph-mgr && -x $candidate/ceph ]]; then
      echo "$candidate"
      return
    fi
  done
  echo "error: ceph-mon/ceph-mgr not found; set CEPH_BIN or install ceph (e.g. nix shell nixpkgs#ceph)" >&2
  exit 1
}

free_port() {
  python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()'
}

# Read caps directly from the checked-in CephClient manifest so the test never
# drifts from production.
cap_keys=$(yq_cmd eval 'select(.kind == "CephClient" and .metadata.name == "maintenance") | .spec.caps | keys | join(",")' "$manifest")
if [[ $cap_keys != "mon" ]]; then
  echo "FAIL: expected CephClient/maintenance to declare only mon caps, got: $cap_keys" >&2
  exit 1
fi

mon_cap=$(yq_cmd eval 'select(.kind == "CephClient" and .metadata.name == "maintenance") | .spec.caps.mon' "$manifest")
if [[ -z $mon_cap || $mon_cap == "null" ]]; then
  echo "FAIL: empty spec.caps.mon in $manifest" >&2
  exit 1
fi
if grep -q 'allow service mon' <<<"$mon_cap"; then
  echo "FAIL: spec.caps.mon must not include 'allow service mon' (exposes config dump)" >&2
  exit 1
fi

ceph_bin=$(find_ceph_bin)
echo "Using Ceph binaries: $ceph_bin"

workdir=$(mktemp -d "${TMPDIR:-/tmp}/ceph-caps-test.XXXXXX")
mon_pid=
mgr_pid=

cleanup() {
  local rc=$?
  for pid in ${mgr_pid:+"$mgr_pid"} ${mon_pid:+"$mon_pid"}; do
    if kill -0 "$pid" 2>/dev/null; then
      kill "$pid" 2>/dev/null || true
    fi
  done
  for pid in ${mgr_pid:+"$mgr_pid"} ${mon_pid:+"$mon_pid"}; do
    wait "$pid" 2>/dev/null || true
  done
  rm -rf "$workdir"
  exit "$rc"
}
trap cleanup EXIT

port=$(free_port)
fsid=$(python3 -c 'import uuid; print(uuid.uuid4())')
mkdir -p "$workdir/run" "$workdir/log" "$workdir/mon-a" "$workdir/mgr-x"

cat >"$workdir/ceph.conf" <<EOF
[global]
fsid = $fsid
mon_host = v2:127.0.0.1:$port
auth_cluster_required = cephx
auth_service_required = cephx
auth_client_required = cephx
run_dir = $workdir/run
admin_socket = ""
log_file = $workdir/log/\$name.log
mon_data = $workdir/mon-\$id
mgr_data = $workdir/mgr-\$id
keyring = $workdir/\$name.keyring
mon_allow_pool_size_one = true
ms_bind_msgr1 = false
EOF

"$ceph_bin/ceph-authtool" --create-keyring "$workdir/mon.keyring" \
  --gen-key -n mon. --cap mon 'allow *' >/dev/null
"$ceph_bin/ceph-authtool" --create-keyring "$workdir/client.admin.keyring" \
  --gen-key -n client.admin --cap mon 'allow *' --cap osd 'allow *' \
  --cap mds 'allow *' --cap mgr 'allow *' >/dev/null
"$ceph_bin/ceph-authtool" "$workdir/mon.keyring" \
  --import-keyring "$workdir/client.admin.keyring" >/dev/null
cp "$workdir/mon.keyring" "$workdir/mon.a.keyring"

"$ceph_bin/monmaptool" --create --addv a "v2:127.0.0.1:$port" \
  --fsid "$fsid" "$workdir/monmap" >/dev/null 2>&1
"$ceph_bin/ceph-mon" -c "$workdir/ceph.conf" --mkfs -i a \
  --monmap "$workdir/monmap" --keyring "$workdir/mon.keyring" >/dev/null 2>&1

"$ceph_bin/ceph-mon" -c "$workdir/ceph.conf" -f -i a >/dev/null 2>&1 &
mon_pid=$!

admin_ceph() {
  timeout 20 "$ceph_bin/ceph" -c "$workdir/ceph.conf" -n client.admin --connect-timeout 10 "$@"
}

# Wait for mon to respond.
for _ in $(seq 30); do
  if admin_ceph status >/dev/null 2>&1; then
    break
  fi
  sleep 1
done
admin_ceph status >/dev/null

# Start a single ceph-mgr so balancer config propagation and mgr fail are tested.
admin_ceph auth get-or-create mgr.x \
  mon 'allow profile mgr' osd 'allow *' mds 'allow *' \
  -o "$workdir/mgr.x.keyring" >/dev/null
"$ceph_bin/ceph-mgr" -c "$workdir/ceph.conf" -f -i x >/dev/null 2>&1 &
mgr_pid=$!

mgr_ready=0
for _ in $(seq 60); do
  if admin_ceph mgr stat 2>/dev/null | grep -q '"available": true'; then
    mgr_ready=1
    break
  fi
  sleep 1
done
if ((mgr_ready == 0)); then
  echo "FAIL: ceph-mgr did not become available" >&2
  exit 1
fi

# Seed a dashboard secret and a separate balancer option to verify denial.
admin_ceph config-key set mgr/dashboard/RGW_API_SECRET_KEY dummy-test-secret >/dev/null 2>&1
admin_ceph config set mgr mgr/balancer/begin_weekday 1 >/dev/null

# Create client.maintenance with ONLY the manifest's mon cap.
admin_ceph auth get-or-create client.maintenance mon "$mon_cap" \
  -o "$workdir/client.maintenance.keyring" >/dev/null

maint_ceph() {
  CEPH_ARGS="--name client.maintenance" \
    timeout 20 "$ceph_bin/ceph" -c "$workdir/ceph.conf" --connect-timeout 10 "$@"
}

failures=0
passed=0

expect_allow() {
  local out rc=0
  out=$(maint_ceph "$@" 2>&1) || rc=$?
  if ((rc == 0)); then
    passed=$((passed + 1))
    printf 'PASS [allow] %-52s\n' "$*"
  else
    failures=$((failures + 1))
    printf 'FAIL [allow] %-52s rc=%s out=%s\n' "$*" "$rc" "$(tr '\n' ' ' <<<"$out" | cut -c1-120)" >&2
  fi
}

expect_deny() {
  local out rc=0
  out=$(maint_ceph "$@" 2>&1) || rc=$?
  if ((rc != 0)) && ! grep -q 'dummy-test-secret' <<<"$out"; then
    passed=$((passed + 1))
    printf 'PASS [deny ] %-52s rc=%s\n' "$*" "$rc"
  else
    failures=$((failures + 1))
    printf 'FAIL [deny ] %-52s rc=%s out=%s\n' "$*" "$rc" "$(tr '\n' ' ' <<<"$out" | cut -c1-120)" >&2
  fi
}

wait_balancer_active() {
  local want=$1 state=""
  # Ceph's balancer module refreshes on its 60s sleep_interval by default.
  for _ in $(seq 45); do
    state=$(admin_ceph balancer status 2>/dev/null | grep '"active"' || true)
    if grep -q "$want" <<<"$state"; then
      passed=$((passed + 1))
      printf 'PASS [check] balancer status active=%s\n' "$want"
      return
    fi
    sleep 2
  done
  failures=$((failures + 1))
  printf 'FAIL [check] balancer status expected active=%s, got: %s\n' "$want" "$state" >&2
}

echo "--- Allowed commands (via CEPH_ARGS=--name client.maintenance)"
expect_allow status
expect_allow health detail
expect_allow osd set noout
expect_allow osd unset noout

expect_allow config set mgr mgr/balancer/active false
val=$(maint_ceph config get mgr mgr/balancer/active)
if [[ $val == "false" ]]; then
  passed=$((passed + 1))
  printf 'PASS [check] config get mgr mgr/balancer/active -> false\n'
else
  failures=$((failures + 1))
  printf 'FAIL [check] expected false, got: %s\n' "$val" >&2
fi
wait_balancer_active false

expect_allow config set mgr mgr/balancer/active true
val=$(maint_ceph config get mgr mgr/balancer/active)
if [[ $val == "true" ]]; then
  passed=$((passed + 1))
  printf 'PASS [check] config get mgr mgr/balancer/active -> true\n'
else
  failures=$((failures + 1))
  printf 'FAIL [check] expected true, got: %s\n' "$val" >&2
fi
wait_balancer_active true

echo "--- Denied commands"
denied_commands=(
  "config set mgr mgr/balancer/active maybe"
  "config set mgr mgr/balancer/mode crush-compat"
  "config set mgr mgr/balancer/begin_weekday 3"
  "config set mon mgr/balancer/active false"
  "config set global mgr/balancer/active false"
  "config rm mgr mgr/balancer/active"
  "config get mgr mgr/balancer/begin_weekday"
  "config get mgr mgr/dashboard/RGW_API_SECRET_KEY"
  "config dump"
  "config log"
  "config-key get mgr/dashboard/RGW_API_SECRET_KEY"
  "config-key dump"
  "auth get client.admin"
  "auth ls"
  "mon dump"
  "report"
  "df"
  "health"
  "health mute OSD_DOWN"
  "osd set pause"
  "osd set noout extra"
  "osd pool ls"
  "pg stat"
  "balancer status"
  "balancer off"
  "mgr dump"
  "mgr module disable balancer"
  "tell mon.a config get keyring"
  "log last 5"
  "fsid"
  "versions"
)

for cmd in "${denied_commands[@]}"; do
  # shellcheck disable=SC2086
  expect_deny $cmd
done

echo "--- Final allowed command (fails the single test mgr)"
expect_allow mgr fail

echo "Summary: $passed passed, $failures failed."
((failures == 0))

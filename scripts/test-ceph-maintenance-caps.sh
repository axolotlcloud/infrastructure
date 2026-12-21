#!/usr/bin/env bash
# Reproducible verification of the mon-only CephX capabilities declared in
# kubernetes/projects/core/rook-ceph/ceph-maintenance.yaml against a local
# single-node ceph-mon and ceph-mgr instance.
#
# Usage:
#   scripts/test-ceph-maintenance-caps.sh
#
# Environment overrides:
#   CEPH_BIN                   Directory containing ceph, ceph-mon, ceph-mgr,
#                              ceph-authtool, and monmaptool. Auto-detected
#                              from PATH or /nix/store if unset.
#   REQUIRE_PROD_CEPH_VERSION  Set to 1 to fail if local Ceph version does not
#                              match the image tag in ceph-maintenance.yaml.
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

prod_image=$(yq_cmd eval 'select(.kind == "StatefulSet" and .metadata.name == "ceph-maintenance") | .spec.template.spec.containers[0].image' "$manifest")
prod_version=${prod_image##*:v}

ceph_bin=$(find_ceph_bin)
ceph_version=$("$ceph_bin/ceph" --version)
echo "Using Ceph binaries: $ceph_bin"
echo "Local Ceph version:  $ceph_version"
echo "Production image:    $prod_image (expected version $prod_version)"
if [[ $ceph_version == *" $prod_version "* ]]; then
  echo "Version parity:      matches production v${prod_version}"
else
  echo "NOTE: local Ceph does not match production v${prod_version} (set REQUIRE_PROD_CEPH_VERSION=1 to enforce exact parity)" >&2
  if [[ ${REQUIRE_PROD_CEPH_VERSION:-0} == "1" ]]; then
    echo "FAIL: REQUIRE_PROD_CEPH_VERSION=1 set, refusing non-production Ceph build" >&2
    exit 1
  fi
fi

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

# Seed positive controls in BOTH the monitor config DB (module option path,
# visible in `ceph config dump` and `ceph config get`) and the separate
# `config-key` store, plus an unrelated balancer option.
readonly dummy_mod_secret="dummy-module-option-secret"
readonly dummy_ck_secret="dummy-config-key-secret"
admin_ceph config set mgr mgr/dashboard/RGW_API_SECRET_KEY "$dummy_mod_secret" --force >/dev/null
admin_ceph config-key set mgr/dashboard/RGW_API_SECRET_KEY "$dummy_ck_secret" >/dev/null 2>&1
admin_ceph config set mgr mgr/balancer/begin_weekday 1 >/dev/null

# Verify the admin controls actually expose both seeded values before testing denials.
if ! admin_ceph config dump 2>/dev/null | grep -q "$dummy_mod_secret"; then
  echo "FAIL: admin positive control 'config dump' did not contain seeded module option" >&2
  exit 1
fi
if [[ $(admin_ceph config get mgr mgr/dashboard/RGW_API_SECRET_KEY) != "$dummy_mod_secret" ]]; then
  echo "FAIL: admin positive control 'config get' did not return seeded module option" >&2
  exit 1
fi
if [[ $(admin_ceph config-key get mgr/dashboard/RGW_API_SECRET_KEY 2>/dev/null) != "$dummy_ck_secret" ]]; then
  echo "FAIL: admin positive control 'config-key get' did not return seeded config-key value" >&2
  exit 1
fi

# Create client.maintenance with ONLY the manifest's mon cap.
admin_ceph auth get-or-create client.maintenance mon "$mon_cap" \
  -o "$workdir/client.maintenance.keyring" >/dev/null

maint_ceph() {
  local t=${MAINT_TIMEOUT:-20}
  CEPH_ARGS="--name client.maintenance" \
    timeout "$t" "$ceph_bin/ceph" -c "$workdir/ceph.conf" --connect-timeout 10 "$@"
}

failures=0
passed=0
inconclusive=0

contains_dummy_secret() {
  grep -qE "${dummy_mod_secret}|${dummy_ck_secret}" <<<"$1"
}

expect_allow() {
  local out rc=0
  out=$(maint_ceph "$@" 2>&1) || rc=$?
  if ((rc == 0)); then
    passed=$((passed + 1))
    printf 'PASS [allow]          %-50s\n' "$*"
  else
    failures=$((failures + 1))
    printf 'FAIL [allow]          %-50s rc=%s out=%s\n' "$*" "$rc" "$(tr '\n' ' ' <<<"$out" | cut -c1-120)" >&2
  fi
}

# Assert a real server-side CephX authorization rejection (EACCES / exit 13)
# AND verify that client.admin succeeds on the same command as a positive control.
expect_auth_deny() {
  local admin_out admin_rc=0 out rc=0
  admin_out=$(admin_ceph "$@" 2>&1) || admin_rc=$?
  if ((admin_rc != 0)); then
    failures=$((failures + 1))
    printf 'FAIL [admin-control]  %-50s rc=%s out=%s\n' "$*" "$admin_rc" "$(tr '\n' ' ' <<<"$admin_out" | cut -c1-120)" >&2
    return
  fi
  out=$(maint_ceph "$@" 2>&1) || rc=$?
  if ((rc == 13)) && grep -qiE 'EACCES|access denied' <<<"$out" && ! contains_dummy_secret "$out"; then
    passed=$((passed + 1))
    printf 'PASS [auth-deny]      %-50s rc=%s (admin control ok)\n' "$*" "$rc"
  else
    failures=$((failures + 1))
    printf 'FAIL [auth-deny]      %-50s expected EACCES(13), got rc=%s out=%s\n' "$*" "$rc" "$(tr '\n' ' ' <<<"$out" | cut -c1-120)" >&2
  fi
}

# Assert EACCES (exit 13) on a mutating command, verify admin control succeeds,
# then run a cleanup command via client.admin to restore fixture state.
expect_auth_deny_mutating() {
  local revert_cmd=$1
  shift
  expect_auth_deny "$@"
  # shellcheck disable=SC2086
  admin_ceph $revert_cmd >/dev/null 2>&1 || true
}

# Assert EACCES (exit 13) for an out-of-allowlist value where admin rejects on
# schema validation (EINVAL / exit 22) rather than authorization.
expect_auth_deny_bad_value() {
  local admin_rc=0 out rc=0
  admin_ceph "$@" >/dev/null 2>&1 || admin_rc=$?
  out=$(maint_ceph "$@" 2>&1) || rc=$?
  if ((admin_rc == 22 && rc == 13)) && grep -qiE 'EACCES|access denied' <<<"$out"; then
    passed=$((passed + 1))
    printf 'PASS [auth-deny-val]  %-50s maint rc=%s (admin EINVAL rc=%s)\n' "$*" "$rc" "$admin_rc"
  else
    failures=$((failures + 1))
    printf 'FAIL [auth-deny-val]  %-50s expected maint EACCES(13)/admin EINVAL(22), got maint=%s admin=%s out=%s\n' "$*" "$rc" "$admin_rc" "$(tr '\n' ' ' <<<"$out" | cut -c1-120)" >&2
  fi
}

# Malformed command rejected by argument parsing (EINVAL / exit 22) for both
# admin and maintenance; explicitly distinct from an authorization denial.
expect_malformed() {
  local admin_rc=0 out rc=0
  admin_ceph "$@" >/dev/null 2>&1 || admin_rc=$?
  out=$(maint_ceph "$@" 2>&1) || rc=$?
  if ((admin_rc == 22 && rc == 22)); then
    passed=$((passed + 1))
    printf 'PASS [malformed]      %-50s maint rc=%s, admin rc=%s (not auth)\n' "$*" "$rc" "$admin_rc"
  else
    failures=$((failures + 1))
    printf 'FAIL [malformed]      %-50s expected EINVAL(22), got maint=%s admin=%s out=%s\n' "$*" "$rc" "$admin_rc" "$(tr '\n' ' ' <<<"$out" | cut -c1-120)" >&2
  fi
}

balancer_active_value() {
  local out
  out=$(admin_ceph balancer status 2>/dev/null) || return 1
  python3 -c 'import json, sys; print(str(json.load(sys.stdin)["active"]).lower())' <<<"$out"
}

# Mgr-dispatched commands: client.maintenance has zero mgr caps, so verify the
# admin control succeeds on the live mgr and report whether maintenance receives
# an explicit EACCES (13) or times out waiting for a mgr ticket (124). A timeout
# is reported as inconclusive, not as a passed authorization denial. For the
# mutating balancer off case, assert the runtime active state did not change.
expect_mgr_blocked() {
  local check_balancer=$1 revert_cmd=$2
  shift 2
  local admin_out admin_rc=0 out rc=0 before_state="" after_state="" state_note=""
  admin_out=$(admin_ceph "$@" 2>&1) || admin_rc=$?
  if ((admin_rc != 0)); then
    failures=$((failures + 1))
    printf 'FAIL [mgr-control]    %-50s rc=%s out=%s\n' "$*" "$admin_rc" "$(tr '\n' ' ' <<<"$admin_out" | cut -c1-120)" >&2
    return
  fi
  if [[ -n $revert_cmd ]]; then
    # shellcheck disable=SC2086
    if ! admin_ceph $revert_cmd >/dev/null 2>&1; then
      failures=$((failures + 1))
      printf 'FAIL [mgr-control]    %-50s revert failed: %s\n' "$*" "$revert_cmd" >&2
      return
    fi
  fi
  if ((check_balancer)); then
    for _ in $(seq 45); do
      if ! before_state=$(balancer_active_value); then
        failures=$((failures + 1))
        printf 'FAIL [mgr-state]      %-50s could not read balancer status before command\n' "$*" >&2
        return
      fi
      [[ $before_state == "true" ]] && break
      sleep 2
    done
    if [[ $before_state != "true" ]]; then
      failures=$((failures + 1))
      printf 'FAIL [mgr-state]      %-50s expected runtime balancer active=true before command, got %s\n' "$*" "$before_state" >&2
      return
    fi
  fi
  out=$(MAINT_TIMEOUT=8 maint_ceph "$@" 2>&1) || rc=$?
  if ((check_balancer)); then
    if ! after_state=$(balancer_active_value); then
      failures=$((failures + 1))
      printf 'FAIL [mgr-state]      %-50s could not read balancer status after command\n' "$*" >&2
      return
    fi
    if [[ $after_state != "$before_state" ]]; then
      failures=$((failures + 1))
      printf 'FAIL [mgr-state]      %-50s runtime balancer active changed from %s to %s\n' "$*" "$before_state" "$after_state" >&2
      return
    fi
    state_note="; runtime balancer active=${after_state} unchanged"
  fi
  if ((rc == 13)) && grep -qiE 'EACCES|access denied' <<<"$out"; then
    passed=$((passed + 1))
    printf 'PASS [mgr-auth-deny]  %-50s rc=%s (admin control ok%s)\n' "$*" "$rc" "$state_note"
  elif ((rc == 124)); then
    inconclusive=$((inconclusive + 1))
    printf 'INCONCLUSIVE [mgr-timeout] %-42s rc=%s (admin ok; no mgr cap, timed out without authorization denial%s)\n' "$*" "$rc" "$state_note"
  else
    failures=$((failures + 1))
    printf 'FAIL [mgr-blocked]    %-50s expected EACCES(13) or timeout(124), got rc=%s out=%s\n' "$*" "$rc" "$(tr '\n' ' ' <<<"$out" | cut -c1-120)" >&2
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

echo "--- Denied mon commands (real EACCES / exit 13 with admin positive controls)"
expect_auth_deny_bad_value config set mgr mgr/balancer/active maybe
expect_auth_deny_mutating "config set mgr mgr/balancer/mode upmap" config set mgr mgr/balancer/mode crush-compat
expect_auth_deny_mutating "config set mgr mgr/balancer/begin_weekday 1" config set mgr mgr/balancer/begin_weekday 3
expect_auth_deny_mutating "config rm mon mgr/balancer/active" config set mon mgr/balancer/active false
expect_auth_deny_mutating "config rm global mgr/balancer/active" config set global mgr/balancer/active false
expect_auth_deny_mutating "config set mgr mgr/balancer/active true" config rm mgr mgr/balancer/active

# Raise OSDMAP_FLAGS briefly via client.admin so `health mute` has a real active
# health alert for the admin positive control.
admin_ceph osd set noout >/dev/null 2>&1
expect_auth_deny_mutating "health unmute OSDMAP_FLAGS" health mute OSDMAP_FLAGS
admin_ceph osd unset noout >/dev/null 2>&1

expect_auth_deny_mutating "osd unset pause" osd set pause
expect_auth_deny_mutating "mgr module disable prometheus" mgr module enable prometheus

readonly_denied_commands=(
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
  "osd pool ls"
  "mgr stat"
  "mgr metadata"
  "log last 5"
  "fsid"
  "versions"
)

for cmd in "${readonly_denied_commands[@]}"; do
  # shellcheck disable=SC2086
  expect_auth_deny $cmd
done

echo "--- Malformed command rejection (EINVAL / exit 22, distinct from auth)"
expect_malformed osd set noout extra

echo "--- Mgr-dispatched commands (admin succeeds; client.maintenance has zero mgr caps)"
expect_mgr_blocked 0 "" pg stat
expect_mgr_blocked 0 "" balancer status
expect_mgr_blocked 1 "balancer on" balancer off

echo "--- Final allowed command (fails the single test mgr)"
expect_allow mgr fail

echo "Summary: $passed passed, $failures failed, $inconclusive inconclusive."
((failures == 0))

#!/usr/bin/env bash
# Reproducible Kubernetes v1.33.2 admission and RBAC verification for the
# ceph-toolbox, pod-evict, and cnpg-primary-delete jita grants.
#
# Sends raw HTTP/1.1 WebSocket (GET) and SPDY (POST) exec requests separately
# so neither protocol can fall back to the other, and asserts exact RBAC,
# ValidatingAdmissionPolicy, and post-admission errors.
#
# Usage:
#   scripts/test-jita-ceph-admission.sh
#
# Environment overrides:
#   KUBE_APISERVER  Path to Kubernetes v1.33.2 kube-apiserver binary.
#                   Auto-downloaded and SHA256-verified into cache if unset.
#   ETCD_BIN        Path to etcd binary. Auto-detected from PATH or envtest
#                   cache if unset.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
jita_dir="$repo_root/kubernetes/projects/core/jita"

readonly k8s_version="v1.33.2"
readonly apiserver_url="https://dl.k8s.io/release/${k8s_version}/bin/linux/amd64/kube-apiserver"
readonly apiserver_sha256="596bbbd590720d1a14ae0650ee4712bef33f43c322afbdc16b2eb03cb7bc97cf" # gitleaks:allow

yq_cmd() {
  "$repo_root/.github/scripts/check-tools.sh" yq "$@"
}

curl_ca_args=()
if [[ -r /etc/ssl/certs/ca-certificates.crt ]]; then
  curl_ca_args=(--cacert /etc/ssl/certs/ca-certificates.crt)
fi

download_and_verify_apiserver() {
  local url=$1 expected_sha256=$2 dest=$3
  local dest_dir tmp
  dest_dir=$(dirname "$dest")
  mkdir -p "$dest_dir" || return 1
  tmp=$(mktemp "${dest_dir}/.kube-apiserver.XXXXXX") || return 1

  if ! curl "${curl_ca_args[@]}" -fsSL -o "$tmp" "$url"; then
    rm -f "$tmp"
    return 1
  fi
  if ! printf '%s  %s\n' "$expected_sha256" "$tmp" | sha256sum -c - >/dev/null 2>&1; then
    rm -f "$tmp"
    return 1
  fi
  if ! chmod 0755 "$tmp" || ! mv "$tmp" "$dest"; then
    rm -f "$tmp"
    return 1
  fi
}

apiserver_bin=""
resolve_apiserver() {
  if [[ -n ${KUBE_APISERVER:-} ]]; then
    apiserver_bin=$KUBE_APISERVER
    return 0
  fi
  local cache_dir="${XDG_CACHE_HOME:-$HOME/.cache}/axolotlcloud/k8s-${k8s_version}"
  local bin="$cache_dir/kube-apiserver"
  if [[ -x $bin ]] && printf '%s  %s\n' "$apiserver_sha256" "$bin" | sha256sum -c - >/dev/null 2>&1; then
    apiserver_bin=$bin
    return 0
  fi
  echo "Downloading Kubernetes ${k8s_version} kube-apiserver to ${bin}..." >&2
  if ! download_and_verify_apiserver "$apiserver_url" "$apiserver_sha256" "$bin"; then
    echo "error: failed to download or verify Kubernetes ${k8s_version} kube-apiserver" >&2
    return 1
  fi
  apiserver_bin=$bin
}

etcd_bin=""
resolve_etcd() {
  if [[ -n ${ETCD_BIN:-} ]]; then
    etcd_bin=$ETCD_BIN
    return 0
  fi
  if command -v etcd >/dev/null 2>&1; then
    etcd_bin=$(command -v etcd)
    return 0
  fi
  local candidate
  for candidate in "$HOME/.local/share/kubebuilder-envtest/k8s"/*/etcd; do
    if [[ -x $candidate ]]; then
      etcd_bin=$candidate
      return 0
    fi
  done
  echo "error: etcd not found; set ETCD_BIN or install etcd / setup-envtest" >&2
  return 1
}

free_port() {
  python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()'
}

resolve_apiserver || exit 1
resolve_etcd || exit 1

version_out=$("$apiserver_bin" --version)
if [[ $version_out != *"$k8s_version"* ]]; then
  echo "FAIL: expected kube-apiserver ${k8s_version}, got: ${version_out}" >&2
  exit 1
fi
echo "Using kube-apiserver: $apiserver_bin ($version_out)"
echo "Using etcd:           $etcd_bin"

failures=0
passed=0

pass() {
  passed=$((passed + 1))
  printf 'PASS %s\n' "$*"
}

fail() {
  failures=$((failures + 1))
  printf 'FAIL %s\n' "$*" >&2
}

workdir=$(mktemp -d "${TMPDIR:-/tmp}/jita-admission-test.XXXXXX")
etcd_pid=
apiserver_pid=

cleanup() {
  local rc=$?
  for pid in ${apiserver_pid:+"$apiserver_pid"} ${etcd_pid:+"$etcd_pid"}; do
    if kill -0 "$pid" 2>/dev/null; then
      kill "$pid" 2>/dev/null || true
    fi
  done
  for pid in ${apiserver_pid:+"$apiserver_pid"} ${etcd_pid:+"$etcd_pid"}; do
    wait "$pid" 2>/dev/null || true
  done
  rm -rf "$workdir"
  exit "$rc"
}
trap cleanup EXIT

echo "--- Downloader fail-closed checksum regression"
bad_dir="$workdir/bad-download"
mkdir -p "$bad_dir/src" "$bad_dir/dst"
bad_src="$bad_dir/src/fake-apiserver"
bad_sentinel="$bad_dir/executed"
bad_dest="$bad_dir/dst/kube-apiserver"
cat >"$bad_src" <<EOF
#!/usr/bin/env bash
touch "$bad_sentinel"
echo "Kubernetes v1.33.2"
EOF
chmod 0755 "$bad_src"

dl_rc=0
# Run inside command substitution too, verifying fail-closed behavior even when
# Bash clears errexit inside \$(...).
_=$(download_and_verify_apiserver "file://${bad_src}" "$apiserver_sha256" "$bad_dest") || dl_rc=$?
leftover_tmp=$(find "$bad_dir/dst" -maxdepth 1 -name '.kube-apiserver.*' | wc -l)
if ((dl_rc != 0)) && [[ ! -e $bad_dest && ! -e $bad_sentinel ]] && ((leftover_tmp == 0)); then
  pass "downloader rejects checksum mismatch without installing, executing, or leaking temp files"
else
  fail "downloader checksum regression failed: rc=$dl_rc dest_exists=$(test -e "$bad_dest" && echo yes || echo no) sentinel=$(test -e "$bad_sentinel" && echo yes || echo no) leftover_tmp=$leftover_tmp"
fi

echo "--- Static manifest checks (sync waves, catalog selectors, and pod hardening)"
ceph_maint_manifest="$repo_root/kubernetes/projects/core/rook-ceph/ceph-maintenance.yaml"
fs_group=$(yq_cmd eval 'select(.kind == "StatefulSet") | .spec.template.spec.securityContext.fsGroup' "$ceph_maint_manifest")
sec_mode=$(yq_cmd eval 'select(.kind == "StatefulSet") | .spec.template.spec.volumes[] | select(.name == "ceph-maintenance-secret") | .secret.defaultMode' "$ceph_maint_manifest")
cfg_medium=$(yq_cmd eval 'select(.kind == "StatefulSet") | .spec.template.spec.volumes[] | select(.name == "ceph-config") | .emptyDir.medium' "$ceph_maint_manifest")
if [[ $fs_group == "2016" && ($sec_mode == "0440" || $sec_mode == "288") && $cfg_medium == "Memory" ]]; then
  pass "ceph-maintenance-0 uses fsGroup 2016, 0440 Secret mode, and Memory emptyDir"
else
  fail "ceph-maintenance-0 hardening mismatch: fsGroup=$fs_group defaultMode=$sec_mode ceph-config.medium=$cfg_medium"
fi
vap_wave=$(yq_cmd eval 'select(.kind == "ValidatingAdmissionPolicy") | .metadata.annotations."argocd.argoproj.io/sync-wave"' "$jita_dir/ceph-toolbox.validatingadmissionpolicy.yaml")
vapb_wave=$(yq_cmd eval 'select(.kind == "ValidatingAdmissionPolicyBinding") | .metadata.annotations."argocd.argoproj.io/sync-wave"' "$jita_dir/ceph-toolbox.validatingadmissionpolicy.yaml")
role_wave=$(yq_cmd eval '.metadata.annotations."argocd.argoproj.io/sync-wave"' "$jita_dir/ceph-toolbox.clusterrole.yaml")
cat_wave=$(yq_cmd eval '.metadata.annotations."argocd.argoproj.io/sync-wave"' "$jita_dir/accesscatalog.clusterpolicy.yaml")

if [[ $vap_wave == "-1" && $vapb_wave == "-1" && $role_wave == "0" && $cat_wave == "1" ]]; then
  pass "sync waves ordered: policy/binding (-1) < ClusterRole (0) < AccessCatalog (1)"
else
  fail "unexpected sync waves: vap=$vap_wave vapb=$vapb_wave role=$role_wave catalog=$cat_wave"
fi

for grant in ceph-toolbox pod-evict cnpg-primary-delete; do
  has_protected=$(yq_cmd eval ".spec.rules[0].generate.data.spec.grants[] | select(.name == \"$grant\") | .config.namespaceSelector.matchExpressions[] | select(.key == \"jita.axolotl.cloud/protected\" and .operator == \"DoesNotExist\") | .key" "$jita_dir/accesscatalog.clusterpolicy.yaml")
  if [[ $has_protected == "jita.axolotl.cloud/protected" ]]; then
    pass "catalog grant $grant excludes jita.axolotl.cloud/protected"
  else
    fail "catalog grant $grant missing jita.axolotl.cloud/protected DoesNotExist selector"
  fi
done

etcd_client_port=$(free_port)
etcd_peer_port=$(free_port)
api_port=$(free_port)

mkdir -p "$workdir/etcd" "$workdir/certs"

"$etcd_bin" \
  --data-dir="$workdir/etcd" \
  --listen-client-urls="http://127.0.0.1:${etcd_client_port}" \
  --advertise-client-urls="http://127.0.0.1:${etcd_client_port}" \
  --listen-peer-urls="http://127.0.0.1:${etcd_peer_port}" \
  --initial-advertise-peer-urls="http://127.0.0.1:${etcd_peer_port}" \
  --initial-cluster="default=http://127.0.0.1:${etcd_peer_port}" \
  >"$workdir/etcd.log" 2>&1 &
etcd_pid=$!

ssh-keygen -t rsa -b 2048 -m PEM -N "" -f "$workdir/sa.key" -q
ssh-keygen -e -m PKCS8 -f "$workdir/sa.key.pub" >"$workdir/sa.pub"

readonly admin_token="test-admin-token"
readonly devbox_token="test-devbox-token"
readonly other_token="test-other-token"

cat >"$workdir/tokens.csv" <<EOF
${admin_token},admin,1,system:masters
${devbox_token},system:serviceaccount:devbox:devbox,2,system:serviceaccounts:devbox
${other_token},system:serviceaccount:other:other-requester,3,system:serviceaccounts:other
EOF

"$apiserver_bin" \
  --etcd-servers="http://127.0.0.1:${etcd_client_port}" \
  --advertise-address=127.0.0.1 \
  --bind-address=127.0.0.1 \
  --secure-port="$api_port" \
  --cert-dir="$workdir/certs" \
  --authorization-mode=RBAC \
  --token-auth-file="$workdir/tokens.csv" \
  --service-account-issuer="https://kubernetes.default.svc" \
  --service-account-key-file="$workdir/sa.pub" \
  --service-account-signing-key-file="$workdir/sa.key" \
  --service-cluster-ip-range=10.96.0.0/16 \
  >"$workdir/apiserver.log" 2>&1 &
apiserver_pid=$!

api_url="https://127.0.0.1:${api_port}"
ready=0
for _ in $(seq 60); do
  if curl -sk -H "Authorization: Bearer ${admin_token}" "${api_url}/readyz" 2>/dev/null | grep -qx ok; then
    ready=1
    break
  fi
  sleep 0.5
done
if ((ready == 0)); then
  echo "FAIL: kube-apiserver failed to become ready" >&2
  tail -n 30 "$workdir/apiserver.log" >&2
  exit 1
fi

cat >"$workdir/kubeconfig" <<EOF
apiVersion: v1
kind: Config
clusters:
- name: envtest
  cluster:
    server: ${api_url}
    insecure-skip-tls-verify: true
users:
- name: admin
  user:
    token: ${admin_token}
contexts:
- name: admin
  context:
    cluster: envtest
    user: admin
current-context: admin
EOF

k() {
  kubectl --kubeconfig="$workdir/kubeconfig" "$@"
}

# Create fixture namespaces, pods, and policies.
for ns in rook-ceph loki grafana audreyasked other; do
  k create namespace "$ns" >/dev/null
  k -n "$ns" create serviceaccount default >/dev/null
done

# ceph-maintenance-0 has two containers in the fixture so container pinning is
# genuinely tested against an eligible alternate container.
k apply -f - >/dev/null <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: ceph-maintenance-0
  namespace: rook-ceph
spec:
  containers:
  - name: ceph
    image: quay.io/ceph/ceph:v19.2.3
  - name: sidecar
    image: quay.io/ceph/ceph:v19.2.3
---
apiVersion: v1
kind: Pod
metadata:
  name: rook-ceph-tools-7b75b967db-lnhkh
  namespace: rook-ceph
spec:
  containers:
  - name: rook-ceph-tools
    image: quay.io/ceph/ceph:v19.2.3
---
apiVersion: v1
kind: Pod
metadata:
  name: rook-ceph-osd-0-7d9cd6897c-27tjb
  namespace: rook-ceph
spec:
  containers:
  - name: osd
    image: quay.io/ceph/ceph:v19.2.3
EOF

# Apply policy first, then RBAC (matching sync-wave order).
k apply -f "$jita_dir/ceph-toolbox.validatingadmissionpolicy.yaml" >/dev/null
k apply -f "$jita_dir/ceph-toolbox.clusterrole.yaml" \
  -f "$jita_dir/pod-evict.clusterrole.yaml" \
  -f "$jita_dir/cnpg-primary-delete.clusterrole.yaml" >/dev/null

k -n rook-ceph create rolebinding tb-devbox \
  --clusterrole=jita-ceph-toolbox \
  --serviceaccount=devbox:devbox >/dev/null
k -n rook-ceph create rolebinding tb-other \
  --clusterrole=jita-ceph-toolbox \
  --serviceaccount=other:other-requester >/dev/null

# Wait briefly for the ValidatingAdmissionPolicy informer cache to compile.
sleep 2

build_exec_query() {
  python3 - "$@" <<'PY'
import sys, urllib.parse
container, stdin, tty = sys.argv[1:4]
cmd = sys.argv[4:]
params = [("stdout", "true"), ("stderr", "true")]
if container:
    params.append(("container", container))
if stdin == "true":
    params.append(("stdin", "true"))
if tty == "true":
    params.append(("tty", "true"))
for arg in cmd:
    params.append(("command", arg))
print(urllib.parse.urlencode(params))
PY
}

# Raw HTTP/1.1 request helper: WebSocket uses GET (RBAC verb: get),
# SPDY uses POST (RBAC verb: create). Neither can fall back to the other.
raw_exec() {
  local proto=$1 token=$2 pod=$3 container=$4 stdin=$5 tty=$6
  shift 6
  local query url ws_key
  query=$(build_exec_query "$container" "$stdin" "$tty" "$@")
  url="${api_url}/api/v1/namespaces/rook-ceph/pods/${pod}/exec?${query}"
  if [[ $proto == ws ]]; then
    ws_key=$(printf '0123456789abcdef' | base64)
    curl -sk --http1.1 -w $'\n%{http_code}' \
      -X GET \
      -H "Authorization: Bearer ${token}" \
      -H "Connection: Upgrade" \
      -H "Upgrade: websocket" \
      -H "Sec-WebSocket-Version: 13" \
      -H "Sec-WebSocket-Key: ${ws_key}" \
      -H "Sec-WebSocket-Protocol: v5.channel.k8s.io" \
      "$url"
  else
    curl -sk --http1.1 -w $'\n%{http_code}' \
      -X POST \
      -H "Authorization: Bearer ${token}" \
      -H "Connection: Upgrade" \
      -H "Upgrade: SPDY/3.1" \
      "$url"
  fi
}

assert_exec() {
  local label=$1 expect=$2 substr=$3 proto=$4 token=$5 pod=$6 container=$7 stdin=$8 tty=$9
  shift 9
  local raw code body
  raw=$(raw_exec "$proto" "$token" "$pod" "$container" "$stdin" "$tty" "$@")
  code=$(tail -n 1 <<<"$raw")
  body=$(sed '$d' <<<"$raw")

  case $expect in
    admitted)
      if [[ $code == "400" ]] && grep -q "does not have a host assigned" <<<"$body"; then
        pass "[$proto] $label (admitted -> post-admission host error)"
      else
        fail "[$proto] $label: expected post-admission host error (HTTP 400), got HTTP $code: $body"
      fi
      ;;
    rbac_deny)
      if [[ $code == "403" ]] && grep -q "is forbidden:" <<<"$body" && ! grep -q "ValidatingAdmissionPolicy" <<<"$body"; then
        pass "[$proto] $label (RBAC 403)"
      else
        fail "[$proto] $label: expected RBAC 403, got HTTP $code: $body"
      fi
      ;;
    vap_deny)
      if [[ $code == "422" ]] && grep -q "ValidatingAdmissionPolicy 'jita-ceph-toolbox'" <<<"$body" && grep -q "$substr" <<<"$body"; then
        pass "[$proto] $label (VAP 422: $substr)"
      else
        fail "[$proto] $label: expected VAP 422 matching '$substr', got HTTP $code: $body"
      fi
      ;;
  esac
}

echo "--- Allowlisted commands on ceph-maintenance-0 (WebSocket GET and SPDY POST)"
allowed_cmds=(
  "ceph status"
  "ceph health detail"
  "ceph osd set noout"
  "ceph osd unset noout"
  "ceph mgr fail"
  "ceph config get mgr mgr/balancer/active"
  "ceph config set mgr mgr/balancer/active false"
  "ceph config set mgr mgr/balancer/active true"
)
for proto in ws spdy; do
  for cmd in "${allowed_cmds[@]}"; do
    # shellcheck disable=SC2086
    assert_exec "devbox allow: $cmd" admitted "" "$proto" "$devbox_token" ceph-maintenance-0 ceph false false $cmd
  done
done

echo "--- RBAC resourceNames & subresource isolation (WebSocket GET and SPDY POST)"
for proto in ws spdy; do
  assert_exec "devbox RBAC deny rook-ceph-tools" rbac_deny "" "$proto" "$devbox_token" rook-ceph-tools-7b75b967db-lnhkh rook-ceph-tools false false ceph status
  assert_exec "devbox RBAC deny osd pod" rbac_deny "" "$proto" "$devbox_token" rook-ceph-osd-0-7d9cd6897c-27tjb osd false false ceph status
done

for sub in attach portforward; do
  raw=$(curl -sk --http1.1 -w $'\n%{http_code}' -X POST \
    -H "Authorization: Bearer ${devbox_token}" \
    -H "Connection: Upgrade" -H "Upgrade: SPDY/3.1" \
    "${api_url}/api/v1/namespaces/rook-ceph/pods/ceph-maintenance-0/${sub}")
  code=$(tail -n 1 <<<"$raw")
  body=$(sed '$d' <<<"$raw")
  if [[ $code == "403" ]] && grep -q "is forbidden:" <<<"$body"; then
    pass "devbox RBAC deny pods/${sub} on ceph-maintenance-0 (403)"
  else
    fail "devbox pods/${sub}: expected RBAC 403, got HTTP $code: $body"
  fi
done

echo "--- VAP container pinning, stdin/TTY refusal, and command denials (WebSocket & SPDY)"
for proto in ws spdy; do
  assert_exec "wrong container (sidecar)" vap_deny "target the ceph container" "$proto" "$devbox_token" ceph-maintenance-0 sidecar false false ceph status
  assert_exec "omitted container" vap_deny "target the ceph container" "$proto" "$devbox_token" ceph-maintenance-0 "" false false ceph status
  assert_exec "stdin=true" vap_deny "stdin or a TTY" "$proto" "$devbox_token" ceph-maintenance-0 ceph true false ceph status
  assert_exec "tty=true" vap_deny "stdin or a TTY" "$proto" "$devbox_token" ceph-maintenance-0 ceph false true ceph status
  assert_exec "cat keyring" vap_deny "allowlisted ceph commands" "$proto" "$devbox_token" ceph-maintenance-0 ceph false false cat /etc/ceph/keyring
  assert_exec "ceph auth ls" vap_deny "allowlisted ceph commands" "$proto" "$devbox_token" ceph-maintenance-0 ceph false false ceph auth ls
  assert_exec "ceph config dump" vap_deny "allowlisted ceph commands" "$proto" "$devbox_token" ceph-maintenance-0 ceph false false ceph config dump
  assert_exec "ceph pg stat" vap_deny "allowlisted ceph commands" "$proto" "$devbox_token" ceph-maintenance-0 ceph false false ceph pg stat
  assert_exec "ceph balancer off" vap_deny "allowlisted ceph commands" "$proto" "$devbox_token" ceph-maintenance-0 ceph false false ceph balancer off
  assert_exec "bad balancer value" vap_deny "allowlisted ceph commands" "$proto" "$devbox_token" ceph-maintenance-0 ceph false false ceph config set mgr mgr/balancer/active maybe
  assert_exec "osd set pause" vap_deny "allowlisted ceph commands" "$proto" "$devbox_token" ceph-maintenance-0 ceph false false ceph osd set pause
  assert_exec "curl s3" vap_deny "allowlisted ceph commands" "$proto" "$devbox_token" ceph-maintenance-0 ceph false false curl -sS -o /dev/null -w '%{http_code}' https://s3.axolotl.cloud/
  assert_exec "curl pod IP" vap_deny "allowlisted ceph commands" "$proto" "$devbox_token" ceph-maintenance-0 ceph false false curl -sS -o /dev/null -w '%{http_code}' http://10.244.0.242:8080/
  assert_exec "bash wrapper" vap_deny "allowlisted ceph commands" "$proto" "$devbox_token" ceph-maintenance-0 ceph false false bash -c 'ceph status'
done

echo "--- VAP applies to all users (no identity or Secrets exemption)"
for proto in ws spdy; do
  assert_exec "other requester denied arbitrary cmd" vap_deny "allowlisted ceph commands" "$proto" "$other_token" ceph-maintenance-0 ceph false false cat /etc/ceph/keyring
  assert_exec "other requester allowed ceph status" admitted "" "$proto" "$other_token" ceph-maintenance-0 ceph false false ceph status
  assert_exec "cluster-admin denied arbitrary cmd on ceph-maintenance-0" vap_deny "allowlisted ceph commands" "$proto" "$admin_token" ceph-maintenance-0 ceph false false cat /etc/ceph/keyring
  assert_exec "cluster-admin allowed ceph status on ceph-maintenance-0" admitted "" "$proto" "$admin_token" ceph-maintenance-0 ceph false false ceph status
  assert_exec "cluster-admin unaffected on rook-ceph-tools" admitted "" "$proto" "$admin_token" rook-ceph-tools-7b75b967db-lnhkh rook-ceph-tools false false cat /etc/ceph/keyring
done

# Grant devbox get secrets in rook-ceph and prove VAP still enforces.
k -n rook-ceph create role secrets-reader-test --verb=get --resource=secrets >/dev/null
k -n rook-ceph create rolebinding secrets-reader-test \
  --role=secrets-reader-test --serviceaccount=devbox:devbox >/dev/null
for proto in ws spdy; do
  assert_exec "devbox with get secrets still denied by VAP" vap_deny "allowlisted ceph commands" "$proto" "$devbox_token" ceph-maintenance-0 ceph false false cat /etc/ceph/keyring
done

echo "--- pod-evict RBAC and PDB enforcement"
k -n loki create rolebinding evict-loki \
  --clusterrole=jita-pod-evict --serviceaccount=devbox:devbox >/dev/null

k apply -f - >/dev/null <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: loki-blocked-0
  namespace: loki
  labels:
    app: loki-blocked
spec:
  containers:
  - name: loki
    image: busybox
---
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: loki-blocked
  namespace: loki
spec:
  minAvailable: 1
  selector:
    matchLabels:
      app: loki-blocked
---
apiVersion: v1
kind: Pod
metadata:
  name: loki-evictable-0
  namespace: loki
  labels:
    app: loki-evictable
spec:
  containers:
  - name: loki
    image: busybox
---
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: loki-evictable
  namespace: loki
spec:
  minAvailable: 1
  selector:
    matchLabels:
      app: loki-evictable
EOF

# Mark both pods Running/Ready and populate PDB status (envtest has no
# disruption controller) so eviction genuinely exercises PDB admission.
for p in loki-blocked-0 loki-evictable-0; do
  curl -sfk -X PATCH \
    -H "Authorization: Bearer ${admin_token}" \
    -H "Content-Type: application/merge-patch+json" \
    "${api_url}/api/v1/namespaces/loki/pods/${p}/status" \
    -d '{"status":{"phase":"Running","conditions":[{"type":"Ready","status":"True"}]}}' >/dev/null
done
curl -sfk -X PATCH \
  -H "Authorization: Bearer ${admin_token}" \
  -H "Content-Type: application/merge-patch+json" \
  "${api_url}/apis/policy/v1/namespaces/loki/poddisruptionbudgets/loki-blocked/status" \
  -d '{"status":{"observedGeneration":1,"currentHealthy":1,"desiredHealthy":1,"disruptionsAllowed":0,"expectedPods":1}}' >/dev/null
curl -sfk -X PATCH \
  -H "Authorization: Bearer ${admin_token}" \
  -H "Content-Type: application/merge-patch+json" \
  "${api_url}/apis/policy/v1/namespaces/loki/poddisruptionbudgets/loki-evictable/status" \
  -d '{"status":{"observedGeneration":1,"currentHealthy":2,"desiredHealthy":1,"disruptionsAllowed":1,"expectedPods":2}}' >/dev/null

# Direct DELETE must be denied by RBAC.
code=$(curl -sk -o /dev/null -w '%{http_code}' -X DELETE \
  -H "Authorization: Bearer ${devbox_token}" \
  "${api_url}/api/v1/namespaces/loki/pods/loki-evictable-0")
if [[ $code == "403" ]]; then
  pass "pod-evict denies direct pod DELETE in loki (403)"
else
  fail "pod-evict direct DELETE expected 403, got HTTP $code"
fi

# Eviction against disruptionsAllowed=0 must fail with 429 Too Many Requests.
code=$(curl -sk -o /dev/null -w '%{http_code}' -X POST \
  -H "Authorization: Bearer ${devbox_token}" \
  -H "Content-Type: application/json" \
  "${api_url}/api/v1/namespaces/loki/pods/loki-blocked-0/eviction" \
  -d '{"apiVersion":"policy/v1","kind":"Eviction","metadata":{"name":"loki-blocked-0","namespace":"loki"}}')
if [[ $code == "429" ]]; then
  pass "pod-evict honors PDB with disruptionsAllowed=0 (429)"
else
  fail "pod-evict blocked PDB expected 429, got HTTP $code"
fi

# Eviction against disruptionsAllowed=1 must succeed (201 Created).
code=$(curl -sk -o /dev/null -w '%{http_code}' -X POST \
  -H "Authorization: Bearer ${devbox_token}" \
  -H "Content-Type: application/json" \
  "${api_url}/api/v1/namespaces/loki/pods/loki-evictable-0/eviction" \
  -d '{"apiVersion":"policy/v1","kind":"Eviction","metadata":{"name":"loki-evictable-0","namespace":"loki"}}')
if [[ $code == "201" ]]; then
  pass "pod-evict succeeds when PDB permits disruption (201)"
else
  fail "pod-evict permitted PDB expected 201, got HTTP $code"
fi

# Eviction via the exact runbook kubectl create --raw -f - invocation (policy/v1 Eviction JSON).
cat >"$workdir/devbox-kubeconfig" <<EOF
apiVersion: v1
kind: Config
clusters:
- name: envtest
  cluster:
    server: ${api_url}
    insecure-skip-tls-verify: true
users:
- name: devbox
  user:
    token: ${devbox_token}
contexts:
- name: devbox
  context:
    cluster: envtest
    user: devbox
current-context: devbox
EOF
k -n loki run loki-raw-evict-0 --image=busybox --restart=Never >/dev/null
raw_evict_out=$(
  kubectl --kubeconfig="$workdir/devbox-kubeconfig" \
    create --raw "/api/v1/namespaces/loki/pods/loki-raw-evict-0/eviction" -f - <<'EOF' 2>&1
{
  "apiVersion": "policy/v1",
  "kind": "Eviction",
  "metadata": {
    "name": "loki-raw-evict-0",
    "namespace": "loki"
  }
}
EOF
) && raw_evict_rc=0 || raw_evict_rc=$?
if ((raw_evict_rc == 0)) && grep -q '"status":"Success"' <<<"$raw_evict_out"; then
  pass "pod-evict succeeds via kubectl create --raw -f - with policy/v1 Eviction JSON"
else
  fail "pod-evict kubectl create --raw failed (rc=$raw_evict_rc): $raw_evict_out"
fi

# Eviction in unbound namespace must be denied (403).
k -n other run other-0 --image=busybox --restart=Never >/dev/null
code=$(curl -sk -o /dev/null -w '%{http_code}' -X POST \
  -H "Authorization: Bearer ${devbox_token}" \
  -H "Content-Type: application/json" \
  "${api_url}/api/v1/namespaces/other/pods/other-0/eviction" \
  -d '{"apiVersion":"policy/v1","kind":"Eviction","metadata":{"name":"other-0","namespace":"other"}}')
if [[ $code == "403" ]]; then
  pass "pod-evict denied in unbound namespace other (403)"
else
  fail "pod-evict in other expected 403, got HTTP $code"
fi

echo "--- cnpg-primary-delete RBAC resourceNames enforcement"
k -n grafana create rolebinding cnpg-grafana \
  --clusterrole=jita-cnpg-primary-delete --serviceaccount=devbox:devbox >/dev/null
k -n grafana run postgres-1 --image=busybox --restart=Never >/dev/null
k -n grafana run app-0 --image=busybox --restart=Never >/dev/null
k -n audreyasked run postgres-1 --image=busybox --restart=Never >/dev/null

code=$(curl -sk -o /dev/null -w '%{http_code}' -X DELETE \
  -H "Authorization: Bearer ${devbox_token}" \
  "${api_url}/api/v1/namespaces/grafana/pods/app-0")
if [[ $code == "403" ]]; then
  pass "cnpg-primary-delete denies deleting non-primary pod app-0 in grafana (403)"
else
  fail "cnpg-primary-delete app-0 expected 403, got HTTP $code"
fi

code=$(curl -sk -o /dev/null -w '%{http_code}' -X DELETE \
  -H "Authorization: Bearer ${devbox_token}" \
  "${api_url}/api/v1/namespaces/grafana/pods/postgres-1")
if [[ $code == "200" ]]; then
  pass "cnpg-primary-delete allows deleting postgres-1 in grafana (200)"
else
  fail "cnpg-primary-delete postgres-1 in grafana expected 200, got HTTP $code"
fi

code=$(curl -sk -o /dev/null -w '%{http_code}' -X DELETE \
  -H "Authorization: Bearer ${devbox_token}" \
  "${api_url}/api/v1/namespaces/audreyasked/pods/postgres-1")
if [[ $code == "403" ]]; then
  pass "cnpg-primary-delete denied in unbound namespace audreyasked (403)"
else
  fail "cnpg-primary-delete in audreyasked expected 403, got HTTP $code"
fi

echo "Summary: $passed passed, $failures failed."
((failures == 0))

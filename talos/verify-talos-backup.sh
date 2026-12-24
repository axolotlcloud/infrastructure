#!/usr/bin/env bash

# Checks talos-backup uploads and keeps verified copies (talos/maintenance.md, section 2.2).
# Maintainers only, on a workstation with an admin kubeconfig, kubectl, aws, jq, and, for
# job and copy, the age identity, age, zstd, and etcdutl. Never run it on the devbox.
#
#   setup                                     Turn on versioning and the 14-day COMPLIANCE object lock,
#                                             and check the lifecycle rules and the bucket policy.
#   check                                     Check versioning, the lock, the lifecycle rules, and the
#                                             bucket policy without changing anything.
#   job <identity> <job> <min-revision>       Verify a completed Job's upload, then write the ciphertext
#                                             and <name>.record into the current directory.
#   copy <identity> <copy> <output-snapshot>  Check a verified copy against <copy>.record and decrypt it
#                                             for talosctl bootstrap --recover-from.
#
# talos/verify-talos-backup-test.sh runs it against stubbed tools.

set -o errexit
set -o nounset
set -o pipefail
shopt -s inherit_errexit 2>/dev/null || true
umask 077
export LC_ALL=C

NS=talos-backup
BUCKET=axolotl-talos-backups
# The bucket owner's keys. The CronJob uses a separate writer that can only upload.
CREDS=rook-ceph-object-user-axolotl-private-object-store-axolotl-talos-backups
OBC=talos-backups-bucket
RETENTION_DAYS=14
# Allowed clock difference, in seconds, between the node, RGW, and the workstation.
SKEW=60
# 2^53 - 1, the largest integer jq handles exactly.
MAX_REVISION=9007199254740991

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

usage() {
  echo "usage: $0 setup | check | job <identity> <job> <min-revision> | copy <identity> <copy> <output-snapshot>" >&2
  exit 2
}

need() {
  for tool in "$@"; do
    command -v "$tool" >/dev/null || fail "$tool not found"
  done
}

# Succeeds if decimal $1 is at most decimal $2, both without leading zeros. No shell arithmetic.
dec_le() {
  if [ "${#1}" -ne "${#2}" ]; then
    [ "${#1}" -lt "${#2}" ]
  else
    [[ $1 < $2 || $1 == "$2" ]]
  fi
}

# Succeeds if $1 is a positive decimal without leading zeros, at most MAX_REVISION.
is_revision() {
  [[ $1 =~ ^[1-9][0-9]{0,15}$ ]] && dec_le "$1" "$MAX_REVISION"
}

# Prints the workstation's current epoch seconds.
now() {
  local n
  n=$(date -u +%s) || fail "date failed"
  [[ $n =~ ^[1-9][0-9]{8,10}$ ]] || fail "unexpected local time $n"
  printf '%s\n' "$n"
}

# Prints the epoch seconds of an ISO 8601 time in UTC; anything else fails.
epoch() {
  local e
  e=$(jq -enr --arg t "$1" '$t | sub("\\.[0-9]+"; "") | sub("\\+00:00$"; "Z") | fromdateiso8601') ||
    fail "unexpected time $1"
  [[ $e =~ ^[1-9][0-9]{8,10}$ ]] || fail "unexpected time $1"
  printf '%s\n' "$e"
}

sha256() {
  if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi
}

# Prints its argument if it's exactly one non-empty line; fails otherwise.
one_line() {
  if [ -z "$1" ] || [ "$(printf '%s\n' "$1" | wc -l | tr -d ' ')" != 1 ]; then fail "$2"; fi
  printf '%s\n' "$1"
}

# Fails unless nothing, not even a dangling symlink, exists at $1.
absent() {
  if [ -e "$1" ] || [ -L "$1" ]; then fail "$1 already exists"; fi
}

W=
PF=
PARTIAL=
RGW_ACCESS_KEY_ID=
RGW_SECRET_ACCESS_KEY=
cleanup() {
  if [ -n "$PF" ]; then
    kill "$PF" 2>/dev/null || true
    wait "$PF" 2>/dev/null || true
  fi
  if [ -n "$PARTIAL" ]; then rm -f -- "$PARTIAL"; fi
  if [ -n "$W" ]; then rm -rf "$W"; fi
}
trap cleanup EXIT
trap 'exit 1' INT TERM
W=$(mktemp -d)

# Fails unless this script's own port-forward is still running.
rgw_alive() {
  if [ -z "$PF" ] || ! kill -0 "$PF" 2>/dev/null; then
    fail "the port-forward to RGW exited: $(cat "$W/port-forward.log")"
  fi
}

# Runs aws s3api against the port-forward with the RGW keys and nothing from the workstation:
# no AWS_* variable (session tokens, profiles, endpoints, CA bundles), no config or credentials
# file, and no proxy. The AWS CLI honors proxy variables even for loopback; kubectl keeps them.
s3api() {
  local op=$1 v
  shift
  (
    for v in $(compgen -e); do
      case $v in AWS_* | HTTP_PROXY | HTTPS_PROXY | ALL_PROXY | http_proxy | https_proxy | all_proxy) unset "$v" ;; esac
    done
    export AWS_ACCESS_KEY_ID=$RGW_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY=$RGW_SECRET_ACCESS_KEY \
      AWS_CONFIG_FILE=/dev/null AWS_SHARED_CREDENTIALS_FILE=/dev/null AWS_REGION=us-east-1 \
      AWS_EC2_METADATA_DISABLED=true AWS_PAGER='' AWS_REQUEST_CHECKSUM_CALCULATION=when_required \
      AWS_RESPONSE_CHECKSUM_VALIDATION=when_required NO_PROXY=127.0.0.1 no_proxy=127.0.0.1
    exec aws s3api "$op" "${S3[@]}" "$@"
  )
}

# Port-forwards a free loopback port to the private RGW and reads the bucket owner's keys,
# unexported, for s3api.
# Signed requests start only after this process reports its own listener, and the process
# must still be running afterward, so no other listener can have answered them.
rgw_connect() {
  local lines port
  kubectl -n rook-ceph port-forward --address 127.0.0.1 svc/rook-ceph-rgw-axolotl-private-object-store :80 \
    >"$W/port-forward.log" 2>&1 &
  PF=$!
  lines=
  for _ in $(seq 30); do
    rgw_alive
    lines=$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\) -> [0-9]*$/\1/p' "$W/port-forward.log")
    [ -z "$lines" ] || break
    sleep 1
  done
  port=$(one_line "$lines" "expected one local port from the port-forward: $(cat "$W/port-forward.log")")
  [[ $port =~ ^[1-9][0-9]{0,4}$ ]] || fail "unexpected local port $port"
  RGW_ACCESS_KEY_ID=$(kubectl -n "$NS" get secret "$CREDS" -o jsonpath='{.data.AccessKey}' | base64 -d)
  RGW_SECRET_ACCESS_KEY=$(kubectl -n "$NS" get secret "$CREDS" -o jsonpath='{.data.SecretKey}' | base64 -d)
  if [ -z "$RGW_ACCESS_KEY_ID" ] || [ -z "$RGW_SECRET_ACCESS_KEY" ]; then fail "no RGW keys in $NS/$CREDS"; fi
  S3=(--endpoint-url "http://127.0.0.1:$port" --output json)
  for _ in $(seq 10); do
    rgw_alive
    s3api head-bucket --bucket "$BUCKET" >/dev/null 2>&1 && break
    sleep 1
  done
  s3api head-bucket --bucket "$BUCKET" >/dev/null
  rgw_alive
}

rgw_disconnect() {
  rgw_alive
  kill "$PF" 2>/dev/null || true
  wait "$PF" 2>/dev/null || true
  PF=
  RGW_ACCESS_KEY_ID=
  RGW_SECRET_ACCESS_KEY=
}

check_bucket() {
  s3api get-bucket-versioning --bucket "$BUCKET" >"$W/versioning.json"
  jq -e '.Status == "Enabled"' "$W/versioning.json" >/dev/null || fail "bucket versioning isn't Enabled"
  s3api get-object-lock-configuration --bucket "$BUCKET" >"$W/lock.json"
  jq -e --argjson d "$RETENTION_DAYS" '.ObjectLockConfiguration
    | .ObjectLockEnabled == "Enabled" and .Rule.DefaultRetention.Mode == "COMPLIANCE"
      and .Rule.DefaultRetention.Days == $d' "$W/lock.json" >/dev/null ||
    fail "the bucket's default retention isn't COMPLIANCE for $RETENTION_DAYS days"
}

# The OBC's rules, each enabled and covering the whole bucket.
check_lifecycle() {
  s3api get-bucket-lifecycle-configuration --bucket "$BUCKET" >"$W/lifecycle.json"
  jq -e --argjson d "$RETENTION_DAYS" '
    def whole: .Status == "Enabled" and (.Prefix // "") == ""
      and (.Filter == null or .Filter == {} or .Filter == {"Prefix": ""});
    [.Rules[]? | select(whole)] as $r
    | any($r[]; .Expiration.Days == $d and .NoncurrentVersionExpiration.NoncurrentDays == 1
        and (.NoncurrentVersionExpiration.NewerNoncurrentVersions | . == null or . == 0))
      and any($r[]; .AbortIncompleteMultipartUpload.DaysAfterInitiation == 1)' \
    "$W/lifecycle.json" >/dev/null ||
    fail "the lifecycle doesn't expire current versions after $RETENTION_DAYS days, noncurrent ones after 1 with no keep-count, and incomplete uploads after 1"
}

# RGW's bucket policy is the one the OBC declares, which lets the writer only upload.
check_policy() {
  kubectl -n "$NS" get objectbucketclaim "$OBC" -o json >"$W/obc.json"
  s3api get-bucket-policy --bucket "$BUCKET" >"$W/policy.json"
  jq -e --slurpfile obc "$W/obc.json" '(.Policy | fromjson)
    == ($obc[0].spec.additionalConfig.bucketPolicy | fromjson)' "$W/policy.json" >/dev/null ||
    fail "the bucket policy doesn't match $NS/$OBC"
}

# Everything an S3 client with the owner's keys could change behind the CronJob's back.
check_all() {
  check_bucket
  check_lifecycle
  check_policy
}

cmd_setup() {
  need kubectl aws jq
  rgw_connect
  s3api put-bucket-versioning --bucket "$BUCKET" --versioning-configuration Status=Enabled
  s3api put-object-lock-configuration --bucket "$BUCKET" --object-lock-configuration \
    "{\"ObjectLockEnabled\":\"Enabled\",\"Rule\":{\"DefaultRetention\":{\"Mode\":\"COMPLIANCE\",\"Days\":$RETENTION_DAYS}}}"
  check_all
  rgw_disconnect
  echo "versioning, the $RETENTION_DAYS-day COMPLIANCE lock, the lifecycle rules, and the bucket policy are on"
}

cmd_check() {
  need kubectl aws jq
  rgw_connect
  check_all
  rgw_disconnect
  echo "versioning, the $RETENTION_DAYS-day COMPLIANCE lock, the lifecycle rules, and the bucket policy are unchanged"
}

# Fails unless $POD still has the selected UID, Succeeded, and the Job as its controller.
check_pod() {
  kubectl -n "$NS" get pod "$POD" -o json >"$W/pod-now.json"
  jq -e --arg uid "$POD_UID" --arg job "$JOB_UID" '.metadata.uid == $uid and .status.phase == "Succeeded"
    and any(.metadata.ownerReferences[]?; .uid == $job and .controller == true)' "$W/pod-now.json" >/dev/null ||
    fail "pod $POD is no longer the selected pod (uid $POD_UID)"
}

# Fails unless the version's lock ends more than the allowed skew after the current time.
# Checks the clock explicitly, so it fails closed even where a caller tests the result.
check_locked() {
  local t
  t=$(now) || exit 1
  [[ $t =~ ^[1-9][0-9]{8,10}$ ]] || fail "unexpected local time $t"
  ((RETAIN_UNTIL > t + SKEW)) || fail "version $VERSION_ID's lock ends at $RETAIN_UNTIL_AT, not more than $SKEW s after the current time ($1)"
}

cmd_job() {
  [ $# -eq 3 ] || usage
  local identity=$1 job=$2 floor=$3
  is_revision "$floor" || fail "min-revision must be a positive decimal etcd revision without leading zeros, at most $MAX_REVISION"
  [[ ${#job} -le 253 && $job =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$ ]] ||
    fail "job must be a Job name (a DNS subdomain)"
  need kubectl aws jq age zstd etcdutl
  [ -r "$identity" ] || fail "can't read $identity"
  NOW=$(now) || exit 1

  # Completion and UID from one GET; then the Job's one succeeded pod, selected by owner UID.
  kubectl -n "$NS" get job -o json -- "$job" >"$W/job.json"
  JOB_UID=$(jq -er --arg n "$job" 'select(.kind == "Job" and .metadata.name == $n
      and any(.status.conditions[]?; .type == "Complete" and .status == "True")
      and all(.status.conditions[]?; .type != "Failed" or .status != "True"))
    | .metadata.uid' "$W/job.json") || fail "job $job isn't Complete"
  [[ $JOB_UID =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] || fail "unexpected job UID $JOB_UID"
  kubectl -n "$NS" get pods -l "batch.kubernetes.io/controller-uid=$JOB_UID" -o json >"$W/pods.json"
  jq -e --arg uid "$JOB_UID" '[.items[] | select(.status.phase == "Succeeded"
      and any(.metadata.ownerReferences[]?; .uid == $uid and .controller == true))]
    | if length == 1 then .[0] else error("found \(length)") end' \
    "$W/pods.json" >"$W/pod.json" || fail "expected exactly one succeeded pod owned by job $job"
  POD=$(jq -er '.metadata.name' "$W/pod.json")
  POD_UID=$(jq -er '.metadata.uid' "$W/pod.json")
  [[ $POD =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] || fail "unexpected pod name $POD"
  [[ $POD_UID =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] || fail "unexpected pod UID $POD_UID"
  jq -e '[.status.containerStatuses[]? | select(.name == "talos-backup")]
    | if length == 1 then .[0].state.terminated | select(.exitCode == 0) else error("found \(length)") end' \
    "$W/pod.json" >"$W/terminated.json" || fail "the talos-backup container of $POD didn't exit 0"
  STARTED_AT=$(jq -er '.startedAt' "$W/terminated.json")
  FINISHED_AT=$(jq -er '.finishedAt' "$W/terminated.json")
  STARTED=$(epoch "$STARTED_AT")
  FINISHED=$(epoch "$FINISHED_AT")
  # Every comparison below is a positive assertion: an arithmetic error fails it.
  ((STARTED <= FINISHED)) || fail "the container finished at $FINISHED_AT, before it started at $STARTED_AT"
  ((FINISHED <= NOW + SKEW)) || fail "the container finished at $FINISHED_AT, in the future"

  # Pod names are unique while a pod exists, so the same UID before and after means these logs are its.
  check_pod
  LOG=$(kubectl -n "$NS" logs "$POD" -c talos-backup)
  check_pod
  KEYS=$(sed -n 's/^.* with key \(axolotl\/axolotl-[^ ]*\.snap\.zst\.age\)$/\1/p' <<<"$LOG")
  RAWS=$(sed -n 's/^.* saved to ".*" (\([0-9]*\) bytes)$/\1/p' <<<"$LOG")
  KEY=$(one_line "$KEYS" "expected one upload key in the log of $POD")
  RAW=$(one_line "$RAWS" "expected one snapshot size in the log of $POD")
  [[ $KEY =~ ^axolotl/axolotl-[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\.snap\.zst\.age$ ]] ||
    fail "unexpected key $KEY"
  [[ $RAW =~ ^[1-9][0-9]{0,14}$ ]] || fail "unexpected size $RAW"
  echo "job $job (uid $JOB_UID): pod $POD ran $STARTED_AT to $FINISHED_AT and logged upload key $KEY ($RAW bytes raw)"

  # RGW's record of that key: one version, no delete marker, written during the pod's run, locked.
  rgw_connect
  check_all
  s3api list-object-versions --bucket "$BUCKET" --prefix "$KEY" >"$W/versions.json"
  jq -e --arg k "$KEY" 'if (.IsTruncated // false) != false then error("truncated listing") else . end
    | ([.DeleteMarkers[]? | select(.Key == $k)] | length) as $dm
    | [.Versions[]? | select(.Key == $k)]
    | if length == 1 and $dm == 0 and .[0].IsLatest == true then .[0]
      else error("found \(length) versions and \($dm) delete markers") end' \
    "$W/versions.json" >"$W/version.json" || fail "expected exactly one version and no delete marker of $KEY"
  VERSION_ID=$(jq -er '.VersionId' "$W/version.json")
  LAST_MODIFIED_AT=$(jq -er '.LastModified' "$W/version.json")
  SIZE=$(jq -er '.Size' "$W/version.json")
  [[ $VERSION_ID =~ ^[A-Za-z0-9._-]+$ && $VERSION_ID != null ]] || fail "unexpected version ID $VERSION_ID"
  [[ $SIZE =~ ^[1-9][0-9]{0,14}$ ]] || fail "unexpected object size $SIZE"
  LAST_MODIFIED=$(epoch "$LAST_MODIFIED_AT")
  ((LAST_MODIFIED >= STARTED - SKEW && LAST_MODIFIED <= FINISHED + SKEW)) ||
    fail "version $VERSION_ID was written at $LAST_MODIFIED_AT, outside the pod's run"

  s3api get-object-retention --bucket "$BUCKET" --key "$KEY" --version-id "$VERSION_ID" >"$W/retention.json"
  MODE=$(jq -er '.Retention.Mode' "$W/retention.json")
  RETAIN_UNTIL_AT=$(jq -er '.Retention.RetainUntilDate' "$W/retention.json")
  RETAIN_UNTIL=$(epoch "$RETAIN_UNTIL_AT")
  [ "$MODE" = COMPLIANCE ] || fail "version $VERSION_ID has retention mode $MODE"
  ((RETAIN_UNTIL >= LAST_MODIFIED + RETENTION_DAYS * 86400 - SKEW)) ||
    fail "version $VERSION_ID is locked only until $RETAIN_UNTIL_AT"
  check_locked "at the retention check"

  s3api get-object --bucket "$BUCKET" --key "$KEY" --version-id "$VERSION_ID" \
    "$W/snapshot.zst.age" >"$W/get-object.json"
  jq -e --arg v "$VERSION_ID" '.VersionId == $v' "$W/get-object.json" >/dev/null || fail "RGW returned another version"
  [ "$(wc -c <"$W/snapshot.zst.age" | tr -d ' ')" = "$SIZE" ] || fail "downloaded size doesn't match the version"
  rgw_disconnect

  # The plaintext stays in $W, which the trap removes.
  SHA_LINE=$(sha256 "$W/snapshot.zst.age")
  SHA=${SHA_LINE%% *}
  [[ $SHA =~ ^[0-9a-f]{64}$ ]] || fail "couldn't hash the ciphertext"
  age -d -i "$identity" "$W/snapshot.zst.age" | zstd -d -q -o "$W/db.snapshot"
  [ "$(wc -c <"$W/db.snapshot" | tr -d ' ')" = "$RAW" ] || fail "raw size doesn't match the log"
  etcdutl snapshot status "$W/db.snapshot" -w json >"$W/status.json"
  REVISION=$(jq -er '.revision | select(type == "number")' "$W/status.json") || fail "unexpected revision in the snapshot status"
  is_revision "$REVISION" || fail "unexpected revision $REVISION"
  dec_le "$floor" "$REVISION" || fail "revision $REVISION is older than the floor $floor"
  # Without --skip-hash-check, this verifies the etcd sha256 trailer.
  etcdutl snapshot restore "$W/db.snapshot" --data-dir "$W/restore" >"$W/restore.log" 2>&1 ||
    fail "etcdutl snapshot restore failed: $(cat "$W/restore.log")"

  OUT=$(basename "$KEY")
  absent "$OUT"
  absent "$OUT.partial"
  absent "$OUT.record"
  RECORD="verified copy: job=$job job_uid=$JOB_UID pod_uid=$POD_UID key=$KEY version_id=$VERSION_ID"
  RECORD="$RECORD last_modified=$LAST_MODIFIED_AT retain_until=$RETAIN_UNTIL_AT size=$SIZE sha256=$SHA"
  RECORD="$RECORD revision=$REVISION floor=$floor"
  # Copy first, then check the lock with the clock read after the copy, so a slow write can't
  # outlast retain-until before the record says the version is locked. The trap removes the
  # partial copy on any failure or signal.
  PARTIAL=$OUT.partial
  cp -- "$W/snapshot.zst.age" "$OUT.partial"
  check_locked "before writing the record"
  mv -- "$OUT.partial" "$OUT"
  PARTIAL=
  printf '%s\n' "$RECORD" >"$OUT.record"
  printf '%s\n' "$RECORD"
}

# Prints one field of the staged record, which must hold exactly one line with that field once.
record_field() {
  local lines values
  lines=$(cat "$W/record")
  one_line "$lines" "$COPY.record must hold exactly one record" >/dev/null
  [[ $lines == "verified copy: "* ]] || fail "$COPY.record isn't a verified copy record"
  values=$(grep -o " $1=[^ ]*" <<<"$lines" | sed "s/^ $1=//") || true
  one_line "$values" "expected exactly one $1 in $COPY.record"
}

cmd_copy() {
  [ $# -eq 3 ] || usage
  local identity=$1 out=$3
  COPY=$2
  need jq age zstd etcdutl
  [ -r "$identity" ] || fail "can't read $identity"
  absent "$out"
  # Each input is read once, into $W; every check and the decryption use those bytes.
  cp -- "$COPY.record" "$W/record"
  cp -- "$COPY" "$W/copy.age"
  WANT_SHA=$(record_field sha256)
  WANT_REVISION=$(record_field revision)
  [[ $WANT_SHA =~ ^[0-9a-f]{64}$ ]] || fail "malformed sha256 in $COPY.record"
  is_revision "$WANT_REVISION" || fail "malformed revision in $COPY.record"

  SHA_LINE=$(sha256 "$W/copy.age")
  [ "${SHA_LINE%% *}" = "$WANT_SHA" ] || fail "$COPY doesn't match the sha256 in its record"
  age -d -i "$identity" "$W/copy.age" | zstd -d -q -o "$W/db.snapshot"
  etcdutl snapshot status "$W/db.snapshot" -w json >"$W/status.json"
  REVISION=$(jq -er '.revision | select(type == "number")' "$W/status.json") || fail "unexpected revision in the snapshot status"
  is_revision "$REVISION" || fail "unexpected revision $REVISION"
  [ "$REVISION" = "$WANT_REVISION" ] || fail "revision $REVISION doesn't match the record's $WANT_REVISION"
  etcdutl snapshot restore "$W/db.snapshot" --data-dir "$W/restore" >"$W/restore.log" 2>&1 ||
    fail "etcdutl snapshot restore failed: $(cat "$W/restore.log")"
  mv -- "$W/db.snapshot" "$out"
  echo "$out matches its record (revision $REVISION); delete it after the restore"
}

[ $# -ge 1 ] || usage
CMD=$1
shift
case $CMD in
  setup)
    [ $# -eq 0 ] || usage
    cmd_setup
    ;;
  check)
    [ $# -eq 0 ] || usage
    cmd_check
    ;;
  job) cmd_job "$@" ;;
  copy) cmd_copy "$@" ;;
  *) usage ;;
esac

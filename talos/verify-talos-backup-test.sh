#!/usr/bin/env bash

# Runs talos/verify-talos-backup.sh against stubbed kubectl, aws, age, zstd, etcdutl,
# sha256sum, and date, one case per check, including the cases from review. Needs bash,
# jq, GNU date, and coreutils; touches no cluster and no network. Run it from anywhere:
#
#   talos/verify-talos-backup-test.sh

set -o errexit
set -o nounset
set -o pipefail

SCRIPT=$(cd "$(dirname "$0")" && pwd)/verify-talos-backup.sh
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
mkdir "$T/bin"
REAL_SHA256SUM=$(command -v sha256sum)
REAL_DATE=$(command -v date)
export REAL_SHA256SUM REAL_DATE
# The cases set their own proxy variables.
unset HTTP_PROXY HTTPS_PROXY ALL_PROXY NO_PROXY http_proxy https_proxy all_proxy no_proxy

# Each stub logs its arguments to $S/calls and answers from files in $S. The RGW keys are
# "dummy"; a tool other than aws that sees them in its environment logs to $S/leaked.
cat >"$T/bin/kubectl" <<'EOF'
#!/usr/bin/env bash
set -eu
echo "kubectl $*" >>"$S/calls"
echo "${HTTPS_PROXY:-}" >>"$S/kubectl-proxy"
if env | grep -q '=dummy$'; then echo "kubectl $*" >>"$S/leaked"; fi
args=" $* "
case $args in
  *" port-forward "*)
    echo $$ >"$S/pf.pid"
    case $(cat "$S/pf") in
      exit) exit 0 ;;
      ok)
        echo "Forwarding from 127.0.0.1:41234 -> 8080"
        exec sleep 300
        ;;
    esac
    ;;
  *" get job "*)
    cat "$S/job.json"
    exit "$(cat "$S/job.rc")"
    ;;
  *" get pods "*) cat "$S/pods.json" ;;
  *" get pod "*)
    n=$(($(cat "$S/pod.calls") + 1))
    echo "$n" >"$S/pod.calls"
    if [ -e "$S/pod-now.$n.json" ]; then cat "$S/pod-now.$n.json"; else jq '.items[0]' "$S/pods.json"; fi
    ;;
  *" logs "*) cat "$S/log.txt" ;;
  *" get objectbucketclaim "*) cat "$S/obc.json" ;;
  *" get secret "*) printf 'dummy' | base64 ;;
  *) exit 1 ;;
esac
EOF

cat >"$T/bin/aws" <<'EOF'
#!/usr/bin/env bash
set -eu
echo "aws $*" >>"$S/calls"
# Every request must reach the script's own, still-running port-forward.
if ! kill -0 "$(cat "$S/pf.pid" 2>/dev/null)" 2>/dev/null || [[ " $* " != *" --endpoint-url http://127.0.0.1:41234 "* ]]; then
  echo "aws $*" >>"$S/unsafe"
fi
# Every request must go direct: no proxy variables, and 127.0.0.1 exempt in both spellings.
for v in HTTP_PROXY HTTPS_PROXY ALL_PROXY http_proxy https_proxy all_proxy; do
  if [ -n "${!v:-}" ]; then echo "aws $* with $v set" >>"$S/proxied"; fi
done
for v in NO_PROXY no_proxy; do
  if [[ ,${!v:-}, != *,127.0.0.1,* ]]; then echo "aws $* without 127.0.0.1 in $v" >>"$S/proxied"; fi
done
# The AWS CLI gets exactly these AWS_* variables, whatever the workstation has set.
want='AWS_ACCESS_KEY_ID=dummy
AWS_CONFIG_FILE=/dev/null
AWS_EC2_METADATA_DISABLED=true
AWS_PAGER=
AWS_REGION=us-east-1
AWS_REQUEST_CHECKSUM_CALCULATION=when_required
AWS_RESPONSE_CHECKSUM_VALIDATION=when_required
AWS_SECRET_ACCESS_KEY=dummy
AWS_SHARED_CREDENTIALS_FILE=/dev/null'
got=$(env | grep '^AWS_' | LC_ALL=C sort)
if [ "$got" != "$want" ]; then echo "aws $* with $(tr '\n' ' ' <<<"$got")" >>"$S/awsenv"; fi
op=$2
case $op in
  head-bucket | put-bucket-versioning | put-object-lock-configuration) ;;
  get-object-retention)
    cat "$S/$op.json"
    if [ -e "$S/clock-on-retention" ]; then cp "$S/clock-on-retention" "$S/clock"; fi
    ;;
  get-object)
    for out; do :; done
    cp "$S/object" "$out"
    jq -n --arg v "$(cat "$S/version-id")" '{VersionId: $v}'
    if [ -e "$S/kill-pf-on-get" ]; then kill "$(cat "$S/pf.pid")"; fi
    ;;
  *) cat "$S/$op.json" ;;
esac
EOF

# Identity transforms: the "ciphertext" is the snapshot, whose first line is the revision.
cat >"$T/bin/age" <<'EOF'
#!/usr/bin/env bash
set -eu
for f; do :; done
cat "$f"
EOF
cat >"$T/bin/zstd" <<'EOF'
#!/usr/bin/env bash
set -eu
cat >"$4"
EOF
cat >"$T/bin/etcdutl" <<'EOF'
#!/usr/bin/env bash
set -eu
if env | grep -q '=dummy$'; then echo "etcdutl $*" >>"$S/leaked"; fi
case $2 in
  status) printf '{"revision": %s}\n' "$(head -n 1 "$3")" ;;
  restore)
    if [ -e "$S/clock-on-restore" ]; then cp "$S/clock-on-restore" "$S/clock"; fi
    ! grep -q corrupt "$3"
    ;;
esac
EOF

# Hashes like sha256sum, then optionally replaces a file, as a sync might.
cat >"$T/bin/sha256sum" <<'EOF'
#!/usr/bin/env bash
set -eu
"$REAL_SHA256SUM" "$@"
if [ -e "$S/replace-after-hash" ]; then cp "$S/replace-after-hash" "$(cat "$S/replace-target")"; fi
EOF

# The script's clock: $S/clock if it exists, so a case can move it mid-run.
cat >"$T/bin/date" <<'EOF'
#!/usr/bin/env bash
set -eu
if [ "$*" = "-u +%s" ] && [ -e "$S/date-fails" ]; then cat "$S/clock"; exit 42; fi
if [ "$*" = "-u +%s" ] && [ -e "$S/clock" ]; then cat "$S/clock"; else exec "$REAL_DATE" "$@"; fi
EOF
# Copying the ciphertext out can move the clock, to model a slow write.
REAL_CP=$(command -v cp)
export REAL_CP
cat >"$T/bin/cp" <<'EOF'
#!/usr/bin/env bash
set -eu
"$REAL_CP" "$@"
case "${!#}" in
  *.partial)
    if [ -e "$S/clock-on-copy" ]; then "$REAL_CP" "$S/clock-on-copy" "$S/clock"; fi
    if [ -e "$S/date-fails-on-copy" ]; then : >"$S/date-fails"; fi
    if [ -e "$S/term-on-copy" ]; then kill -TERM "$PPID"; fi
    ;;
esac
EOF
chmod +x "$T/bin/"*

JOB_UID=11111111-1111-1111-1111-111111111111
POD_UID=22222222-2222-2222-2222-222222222222
KEY=axolotl/axolotl-2026-12-24T00:17:00Z.snap.zst.age
NOW=$(date -u +%s)

iso() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }

# Writes a passing job fixture into a fresh $S: run from -600 to -300 s, written at -400 s.
fixture() {
  local revision=${1:-120} age=${2:-0}
  local started=$((NOW - age - 600)) finished=$((NOW - age - 300)) modified=$((NOW - age - 400))
  export S=$T/case-$CASE
  mkdir -p "$S/out"
  echo ok >"$S/pf"
  echo 0 >"$S/job.rc"
  echo 0 >"$S/pod.calls"
  : >"$S/calls"
  echo identity >"$S/identity"
  printf '%s\nsnapshot body\n' "$revision" >"$S/object"
  local size
  size=$(wc -c <"$S/object" | tr -d ' ')
  echo v1.abc >"$S/version-id"
  jq -n --arg uid "$JOB_UID" '{kind: "Job", metadata: {name: "first-run", uid: $uid},
    status: {conditions: [{type: "Complete", status: "True"}]}}' >"$S/job.json"
  jq -n --arg job "$JOB_UID" --arg uid "$POD_UID" --arg s "$(iso $started)" --arg f "$(iso $finished)" \
    '{items: [{metadata: {name: "first-run-abcde", uid: $uid, ownerReferences: [{uid: $job, controller: true}]},
      status: {phase: "Succeeded", containerStatuses: [{name: "talos-backup",
        state: {terminated: {exitCode: 0, startedAt: $s, finishedAt: $f}}}]}}]}' >"$S/pods.json"
  printf '%s\n' \
    "etcd snapshot for cluster \"axolotl\" saved to \"axolotl-2026-12-24T00:17:00Z.snap\" ($size bytes)" \
    "Uploading axolotl-2026-12-24T00:17:00Z.snap.zst.age to bucket axolotl-talos-backups with key $KEY" >"$S/log.txt"
  echo '{"Status": "Enabled"}' >"$S/get-bucket-versioning.json"
  echo '{"ObjectLockConfiguration": {"ObjectLockEnabled": "Enabled",
    "Rule": {"DefaultRetention": {"Mode": "COMPLIANCE", "Days": 14}}}}' >"$S/get-object-lock-configuration.json"
  jq -n --arg k "$KEY" --arg m "$(iso $modified)" --argjson size "$size" \
    '{Versions: [{Key: $k, VersionId: "v1.abc", IsLatest: true, LastModified: $m, Size: $size}]}' \
    >"$S/list-object-versions.json"
  jq -n --arg r "$(iso $((modified + 14 * 86400)))" '{Retention: {Mode: "COMPLIANCE", RetainUntilDate: $r}}' \
    >"$S/get-object-retention.json"
  echo '{"Rules": [
    {"ID": "AbortIncompleteMultipartUploads", "Status": "Enabled", "Prefix": "",
     "AbortIncompleteMultipartUpload": {"DaysAfterInitiation": 1}},
    {"ID": "ExpireAfter14Days", "Status": "Enabled", "Filter": {"Prefix": ""},
     "Expiration": {"Days": 14}, "NoncurrentVersionExpiration": {"NoncurrentDays": 1}}]}' \
    >"$S/get-bucket-lifecycle-configuration.json"
  local policy='{"Version": "2012-10-17", "Statement": [{"Effect": "Allow",
    "Principal": {"AWS": ["arn:aws:iam:::user/axolotl-talos-backups-writer"]},
    "Action": ["s3:PutObject", "s3:AbortMultipartUpload"], "Resource": ["arn:aws:s3:::axolotl-talos-backups/axolotl/*"]}]}'
  jq -n --arg p "$policy" '{spec: {additionalConfig: {bucketPolicy: $p}}}' >"$S/obc.json"
  jq -n --arg p "$(jq -c . <<<"$policy")" '{Policy: $p}' >"$S/get-bucket-policy.json"
}

PASSED=0
FAILED=0
CASE=0

# run <pass|fail:pattern> <description> <script arguments...>; $S must hold the fixture.
# A fail:<pattern> case must also print a line matching the pattern on stderr.
run() {
  local want=${1%%:*} pattern=${1#fail:} what=$2 got
  [ "$want" = fail ] || pattern=
  shift 2
  local before
  before=$(ls -A "$S/out")
  if (cd "$S/out" && PATH="$T/bin:$PATH" "$SCRIPT" "$@") >"$S/stdout" 2>"$S/stderr"; then got=pass; else got=fail; fi
  local problems=
  [ "$got" = "$want" ] || problems="exited as $got"
  if [ -s "$S/unsafe" ]; then problems="$problems; sent a request without its own port-forward"; fi
  if [ -s "$S/proxied" ]; then problems="$problems; let the AWS CLI use a proxy: $(head -n 1 "$S/proxied")"; fi
  if [ -s "$S/awsenv" ]; then problems="$problems; gave the AWS CLI other settings: $(head -n 1 "$S/awsenv")"; fi
  if [ -s "$S/leaked" ]; then problems="$problems; leaked the RGW keys: $(head -n 1 "$S/leaked")"; fi
  if [ -e "$S/pf.pid" ] && kill -0 "$(cat "$S/pf.pid")" 2>/dev/null; then
    problems="$problems; left its port-forward running"
    kill "$(cat "$S/pf.pid")" 2>/dev/null || true
  fi
  if [ "$want" = fail ] && grep -q '^verified copy:' "$S/stdout"; then problems="$problems; printed a record"; fi
  if [ "$want" = fail ] && [ "$1" = job ] && [ "$(ls -A "$S/out")" != "$before" ]; then problems="$problems; wrote files"; fi
  if [ "$got" = fail ] && [ -n "$pattern" ] && ! grep -q -- "$pattern" "$S/stderr"; then
    problems="$problems; stderr doesn't match '$pattern'"
  fi
  if [ -z "$problems" ]; then
    PASSED=$((PASSED + 1))
    echo "ok   $what"
  else
    FAILED=$((FAILED + 1))
    echo "FAIL $what: ${problems#; }"
    sed 's/^/     /' "$S/stderr"
  fi
}

# new_case <revision> [age in seconds]: a fresh passing fixture.
new_case() {
  CASE=$((CASE + 1))
  fixture "$@"
}

job() { run "$1" "job: $2" job "$S/identity" first-run "$3"; }

# Job mode, finding 1: revisions.
new_case 120 && job pass "happy path" 100
grep -q "^verified copy: .* version_id=v1.abc .* revision=120 floor=100$" "$S/out/$(basename "$KEY").record" ||
  {
    echo "FAIL job: happy path record"
    FAILED=$((FAILED + 1))
  }
grep -q "^job first-run .* and logged upload key $KEY (" "$S/stdout" || {
  echo "FAIL job: happy path doesn't say it logged the upload key"
  FAILED=$((FAILED + 1))
}
new_case 120 && job pass "revision equal to the floor" 120
new_case 9 && job "fail:older than the floor" "revision 9 below floor 10" 10
for floor in 08 0010 0 -1 +5 9223372036854775808 9007199254740992 "1 " ""; do
  new_case 9 && job "fail:min-revision must be" "floor '$floor' is rejected" "$floor"
  if grep -q port-forward "$S/calls"; then
    echo "FAIL job: floor '$floor' started a port-forward"
    FAILED=$((FAILED + 1))
  fi
done
new_case 9007199254740991 && job pass "revision at the maximum" 9007199254740990
for revision in 0 1e3 '"120"' 9007199254740992 18446744073709551616; do
  new_case "$revision" && job "fail:unexpected revision" "snapshot revision $revision is rejected" 1
done

# Finding 2: Job evidence.
new_case && echo 1 >"$S/job.rc" && job "fail:" "kubectl get job prints Complete but exits 1" 100
if grep -q ' get pods ' "$S/calls"; then
  echo "FAIL job: went on after kubectl get job failed"
  FAILED=$((FAILED + 1))
fi
new_case && jq '.status.conditions = [{type: "Complete", status: "False"}]' "$S/job.json" >"$S/j" &&
  mv "$S/j" "$S/job.json" && job "fail:isn't Complete" "job not Complete" 100
new_case && jq '.status.conditions += [{type: "Failed", status: "True"}]' "$S/job.json" >"$S/j" &&
  mv "$S/j" "$S/job.json" && job "fail:isn't Complete" "job Complete and Failed" 100
new_case && jq '.metadata.name = "other"' "$S/job.json" >"$S/j" && mv "$S/j" "$S/job.json" &&
  job "fail:isn't Complete" "a different job" 100
new_case && jq --arg s "$(iso $((NOW - 270)))" '.items[0].status.containerStatuses[0].state.terminated.startedAt = $s' \
  "$S/pods.json" >"$S/p" && mv "$S/p" "$S/pods.json" &&
  jq --arg m "$(iso $((NOW - 285)))" '.Versions[0].LastModified = $m' "$S/list-object-versions.json" >"$S/v" &&
  mv "$S/v" "$S/list-object-versions.json" &&
  jq --arg r "$(iso $((NOW - 285 + 14 * 86400)))" '.Retention.RetainUntilDate = $r' "$S/get-object-retention.json" >"$S/r" &&
  mv "$S/r" "$S/get-object-retention.json" && job "fail:before it started" "startedAt 30 s after finishedAt" 100
new_case && jq --arg f "$(iso $((NOW + 600)))" '.items[0].status.containerStatuses[0].state.terminated.finishedAt = $f' \
  "$S/pods.json" >"$S/p" && mv "$S/p" "$S/pods.json" && job "fail:in the future" "finishedAt in the future" 100
new_case && jq '.items[0] | .metadata.uid = "33333333-3333-3333-3333-333333333333"' "$S/pods.json" >"$S/pod-now.2.json" &&
  job "fail:no longer the selected pod" "pod replaced during the log read" 100
new_case && jq '.items[0] | .metadata.uid = "33333333-3333-3333-3333-333333333333"' "$S/pods.json" >"$S/pod-now.1.json" &&
  job "fail:no longer the selected pod" "pod replaced before the log read" 100
new_case && jq '.items[0].metadata.ownerReferences[0].uid = "44444444-4444-4444-4444-444444444444"' "$S/pods.json" >"$S/p" &&
  mv "$S/p" "$S/pods.json" && job "fail:exactly one succeeded pod" "pod owned by another job" 100
new_case && echo exit >"$S/pf" && job "fail:port-forward to RGW exited" "port-forward exits at once while something else answers" 100
if grep -q '^aws ' "$S/calls"; then
  echo "FAIL job: sent S3 requests after the port-forward exited"
  FAILED=$((FAILED + 1))
fi
new_case && touch "$S/kill-pf-on-get" && job "fail:port-forward to RGW exited" "port-forward dies during the download" 100
new_case 120 $((15 * 86400)) && job "fail:(at the retention check)" "lock already expired" 100
new_case && jq '.Retention.Mode = "GOVERNANCE"' "$S/get-object-retention.json" >"$S/r" &&
  mv "$S/r" "$S/get-object-retention.json" && job "fail:retention mode GOVERNANCE" "GOVERNANCE retention" 100
new_case && printf '120\ncorrupt body!\n' >"$S/object" && job "fail:etcdutl snapshot restore failed" "etcd hash check fails" 100

# Finding 4: setup and the lifecycle rules.
setup() { run "$1" "setup: $2" setup; }
lifecycle() { jq "$1" "$S/get-bucket-lifecycle-configuration.json" >"$S/l" && mv "$S/l" "$S/get-bucket-lifecycle-configuration.json"; }
new_case && setup pass "all rules present"
new_case && echo '{"Rules": []}' >"$S/get-bucket-lifecycle-configuration.json" && setup "fail:lifecycle doesn't" "no rules"
new_case && lifecycle '.Rules[1].Status = "Disabled"' && setup "fail:lifecycle doesn't" "expiry rule disabled"
new_case && lifecycle '.Rules[1].NoncurrentVersionExpiration.NoncurrentDays = 2' && setup "fail:lifecycle doesn't" "noncurrent after 2 days"
new_case && lifecycle 'del(.Rules[1].NoncurrentVersionExpiration)' && setup "fail:lifecycle doesn't" "no noncurrent expiry"
new_case && lifecycle '.Rules[1].Filter.Prefix = "axolotl/x"' && setup "fail:lifecycle doesn't" "expiry for a prefix only"
new_case && lifecycle 'del(.Rules[0])' && setup "fail:lifecycle doesn't" "no multipart abort"
new_case && echo '{"Status": "Suspended"}' >"$S/get-bucket-versioning.json" && setup "fail:versioning isn't Enabled" "versioning not Enabled"
new_case && echo exit >"$S/pf" && setup "fail:port-forward to RGW exited" "port-forward exits at once"

# Finding 3: copy mode reads each input once.
copy_case() {
  new_case 120
  (cd "$S/out" && PATH="$T/bin:$PATH" "$SCRIPT" job "$S/identity" first-run 100) >/dev/null 2>&1
  C=$S/out/$(basename "$KEY")
  rm -f "$S/pf.pid"
}
copy() { run "$1" "copy: $2" copy "$S/identity" "$C" "$S/out/db.snapshot"; }
copy_case && copy pass "happy path"
cmp -s "$S/object" "$S/out/db.snapshot" || {
  echo "FAIL copy: happy path output"
  FAILED=$((FAILED + 1))
}
copy_case && printf '120\nanother valid snapshot\n' >"$S/replace-after-hash" && echo "$C" >"$S/replace-target" &&
  copy pass "source replaced after hashing: decrypts the hashed bytes"
cmp -s "$S/object" "$S/out/db.snapshot" || {
  echo "FAIL copy: decrypted the replacement"
  FAILED=$((FAILED + 1))
}
copy_case && printf '120\nanother valid snapshot\n' >"$C" && copy "fail:doesn't match the sha256" "ciphertext doesn't match the record"
copy_case && sed -i 's/revision=120/revision=0120/' "$C.record" && copy "fail:malformed revision" "record revision 0120"
copy_case && sed -i 's/revision=120/revision=121/' "$C.record" && copy "fail:doesn't match the record's" "record revision differs"
copy_case && printf '%s\n' "$(cat "$C.record")" >>"$C.record" && copy "fail:exactly one record" "record with two lines"
copy_case && rm "$C.record" && copy "fail:\.record" "no record"

# Round 4, finding 1: inherited proxy settings reach kubectl, never the AWS CLI.
PROXY=http://proxy.invalid:3128
with_proxy() {
  HTTP_PROXY=$PROXY HTTPS_PROXY=$PROXY ALL_PROXY=$PROXY http_proxy=$PROXY https_proxy=$PROXY all_proxy=$PROXY \
    NO_PROXY=example.com no_proxy=example.com "$@"
}
kubectl_kept_proxy() {
  if grep -qvx "$PROXY" "$S/kubectl-proxy"; then
    echo "FAIL $1: kubectl didn't get the inherited proxy settings"
    FAILED=$((FAILED + 1))
  fi
}
new_case && with_proxy job pass "inherited proxy settings" 100 && kubectl_kept_proxy job
new_case && with_proxy setup pass "inherited proxy settings" && kubectl_kept_proxy setup

# Round 4, finding 2: the clock is read at the retention check and again before the record.
# The fixture writes the version at NOW - 400 s, so its lock ends 14 days after that.
RETAIN=$((NOW - 400 + 14 * 86400))
new_case && echo "$NOW" >"$S/clock" && echo $((RETAIN + 1)) >"$S/clock-on-retention" &&
  job "fail:(at the retention check)" "clock passes retain-until during get-object-retention" 100
new_case && echo "$NOW" >"$S/clock" && echo $((RETAIN - 30)) >"$S/clock-on-retention" &&
  job "fail:(at the retention check)" "lock ends within the skew at the retention check" 100
new_case && echo "$NOW" >"$S/clock" && echo $((RETAIN + 1)) >"$S/clock-on-restore" &&
  job "fail:(before writing the record)" "clock passes retain-until before the record is written" 100
new_case && echo "$NOW" >"$S/clock" && echo $((RETAIN - 61)) >"$S/clock-on-restore" &&
  job pass "lock ends just over the skew after the last check" 100

# Round 5, finding 1: the lock is checked after the ciphertext is copied out, and a failed
# check leaves no copy behind.
new_case && echo "$NOW" >"$S/clock" && echo $((RETAIN + 1)) >"$S/clock-on-copy" &&
  job "fail:(before writing the record)" "clock passes retain-until during the copy" 100
if compgen -G "$S/out/*" >/dev/null; then
  echo "FAIL job: files left after a failed copy check"
  FAILED=$((FAILED + 1))
fi

# Round 5, finding 2: date failing after printing a valid time fails the run.
new_case && echo "$NOW" >"$S/clock" && touch "$S/date-fails" &&
  job "fail:date failed" "date exits nonzero after printing a valid time" 100

# Round 6, finding 3: date failing at the check after the copy fails the run and leaves no files.
new_case && echo "$NOW" >"$S/clock" && touch "$S/date-fails-on-copy" &&
  job "fail:date failed" "date fails at the lock check after the copy" 100

# Round 6, finding 1: the bucket policy must match the OBC, and check changes nothing.
check() { run "$1" "check: $2" check; }
new_case && check pass "nothing drifted"
if grep -q '^aws s3api put-' "$S/calls"; then
  echo "FAIL check: changed the bucket"
  FAILED=$((FAILED + 1))
fi
new_case && jq '.Policy |= (fromjson | .Statement[0].Action += ["s3:DeleteObject"] | tojson)' "$S/get-bucket-policy.json" >"$S/b" &&
  mv "$S/b" "$S/get-bucket-policy.json" && check "fail:bucket policy doesn't match" "policy grants the writer more"
new_case && echo '{"Policy": "{}"}' >"$S/get-bucket-policy.json" && setup "fail:bucket policy doesn't match" "policy replaced"
new_case && echo '{"Policy": "{}"}' >"$S/get-bucket-policy.json" && job "fail:bucket policy doesn't match" "policy drift fails a job" 100
new_case && jq '.ObjectLockConfiguration.Rule.DefaultRetention.Days = 1' "$S/get-object-lock-configuration.json" >"$S/b" &&
  mv "$S/b" "$S/get-object-lock-configuration.json" && check "fail:default retention isn't COMPLIANCE" "default retention shortened"
new_case && lifecycle 'del(.Rules[1])' && check "fail:lifecycle doesn't" "expiry rule deleted"
new_case && lifecycle 'del(.Rules[1])' && job "fail:lifecycle doesn't" "lifecycle drift fails a job" 100

# Round 6, finding 4: workstation AWS settings never reach the AWS CLI, and the keys reach nothing else.
with_aws() {
  AWS_SESSION_TOKEN=token AWS_SECURITY_TOKEN=token AWS_PROFILE=work AWS_DEFAULT_PROFILE=work \
    AWS_CONFIG_FILE=$S/aws-config AWS_SHARED_CREDENTIALS_FILE=$S/aws-credentials AWS_ACCESS_KEY_ID=AKIAWORK \
    AWS_SECRET_ACCESS_KEY=work AWS_ENDPOINT_URL=http://elsewhere.invalid AWS_ENDPOINT_URL_S3=http://elsewhere.invalid \
    AWS_CA_BUNDLE=/nonexistent AWS_USE_FIPS_ENDPOINT=true AWS_REQUEST_CHECKSUM_CALCULATION=when_supported "$@"
}
new_case && with_aws job pass "inherited AWS settings" 100
new_case && with_aws setup pass "inherited AWS settings"
new_case && with_aws check pass "inherited AWS settings"

# Round 6, findings 5 and 6: job names, listings, existing paths, signals, and records.
for name in -o=yaml "first run" First-run first-run. "first-run;x" ""; do
  new_case && run "fail:must be a Job name" "job: job name '$name' is rejected" job "$S/identity" "$name" 100
  if grep -q '^kubectl ' "$S/calls"; then
    echo "FAIL job: job name '$name' reached kubectl"
    FAILED=$((FAILED + 1))
  fi
done
new_case && jq '.IsTruncated = true' "$S/list-object-versions.json" >"$S/v" && mv "$S/v" "$S/list-object-versions.json" &&
  job "fail:exactly one version" "truncated version listing" 100
new_case && ln -s "$S/elsewhere" "$S/out/$(basename "$KEY").record" && job "fail:already exists" "dangling symlink at the record" 100
if [ -e "$S/elsewhere" ]; then
  echo "FAIL job: followed a dangling symlink"
  FAILED=$((FAILED + 1))
fi
new_case && touch "$S/term-on-copy" && job "fail:" "SIGTERM during the copy" 100
copy_case && sed -i 's/ revision=120/ revision=120 sha256=0000/' "$C.record" && copy "fail:exactly one sha256" "record with a second sha256"
copy_case && sed -i 's/ revision=120/ revision=120 revision=121/' "$C.record" && copy "fail:exactly one revision" "record with a second revision"
copy_case && sed -i 's/^verified copy: /verified: /' "$C.record" && copy "fail:isn't a verified copy record" "record without its prefix"
copy_case && ln -s "$S/elsewhere" "$S/out/db.snapshot" && copy "fail:already exists" "dangling symlink at the output"

# Round 4, finding 3: noncurrent expiry with a keep-count.
new_case && lifecycle '.Rules[1].NoncurrentVersionExpiration.NewerNoncurrentVersions = 5' &&
  setup "fail:no keep-count" "noncurrent expiry keeps 5 newer versions"
new_case && lifecycle '.Rules[1].NoncurrentVersionExpiration.NewerNoncurrentVersions = 0' &&
  setup pass "noncurrent expiry with a keep-count of 0"

echo "$PASSED passed, $FAILED failed"
[ "$FAILED" -eq 0 ]

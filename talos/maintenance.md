# Talos maintenance runbook (devbox agents)

This runbook describes how an agent on the `devbox` VM performs Talos Linux and Kubernetes maintenance on Axolotl Cloud through [jita](https://github.com/axolotlcloud/jita) (`v0.6.1`). It covers read-only preflight checks, exact `jita` grant requests for each operation, between-node gates and stop conditions, and the staged first-run tests.

`kubectl` on `devbox` is read-only. Every mutating Kubernetes or Talos action requires a time-limited `jita` grant approved by the user.

## Cluster layout and provider boundary

Axolotl Cloud runs three hyperconverged bare-metal control-plane nodes (`allowSchedulingOnControlPlanes: true`), each running `etcd`, Kubernetes control-plane static pods, and three Rook Ceph OSDs:

| Node        | IP           | Role                           |
| ----------- | ------------ | ------------------------------ |
| `axolotl-0` | `10.0.10.10` | Control plane, etcd, Ceph OSDs |
| `axolotl-1` | `10.0.10.11` | Control plane, etcd, Ceph OSDs |
| `axolotl-2` | `10.0.10.12` | Control plane, etcd, Ceph OSDs |

- **Current baseline:** Talos `v1.11.6`, Kubernetes `v1.34.13`, etcd `v3.6.18` (pinned by `cluster.etcd.image` in `talos/controlplane-patch-x.yaml`), Secure Boot (`systemd-boot` UKIs), TPM2-bound LUKS2 encryption on `STATE` and `EPHEMERAL`, CNI `none` (Cilium), and `kube-proxy` disabled.
- **Pinned Image Factory schematic:** `factory.talos.dev/metal-installer-secureboot/376567988ad370138ad8b2698212367b8edcb69b5fd68c80be1f2ec7d603b4ba:<tag>`.
- **Talos provider two-tier boundary:**
  - **Tier 1 (`mode: cert`):** Mints short-lived Ed25519 client certificates signed by `jita-system/jita-talos-ca` for `os:reader`, delivered via `Secret` into namespace `devbox` (`--talos-credential-namespaces=devbox`). The provider rejects `os:impersonator`, `os:etcd:backup`, and `os:operator` on every grant, and `os:admin` on every grant except `talos-break-glass` (section 2.9). `target: Required` only sets client defaults (`Default node (cluster-wide)`), not a single-node security boundary, because Talos `apid` forwards RPCs across nodes.
  - **Tier 2 (`mode: controller`):** Runs privileged operations (`EtcdSnapshot`, `Reboot`, `UpgradeOS`, `Rollback`, `UpgradeK8s`, and `ClearFence`) inside `jita-talos-provider` in `jita-system` from immutable `TalosUpgrade` objects (`jita.axolotl.cloud/v1alpha1`, short name `tu`) in namespace `jita`. Etcd snapshots are written atomically with mode `0600` to `/var/lib/jita-talos-provider/etcd-snapshots` (backed by the `jita-talos-etcd-snapshots` PVC on `rook-ceph-block`). Tier 2 never delivers an `os:admin`, `os:operator`, or `os:etcd:backup` certificate or a raw etcd snapshot to `devbox`. These snapshots stay on the cluster. Scheduled, encrypted snapshots come from the separate `talos-backup` CronJob (`kubernetes/projects/core/talos-backup`, section 2.2), which holds its own `os:etcd:backup` Talos ServiceAccount in the protected `talos-backup` namespace.
- **Break-glass access:** The `talos-break-glass` grant delivers an `os:admin` certificate for at most 15 minutes, for incidents the Tier 2 operations can't handle (see section 2.9). NanoKVM out-of-band console access (VLAN 199) stays on a maintainer's workstation, unreachable from `devbox`.
- **Checkpointing:** Store maintenance state or logs under `/home`, never `/tmp`. `/tmp` is an ephemeral `emptyDisk` that is wiped if `devbox` restarts.

### Operational prerequisites and current limits

- **Talos OS server CA (`ca.crt`):** `jita-system/jita-talos-ca` (`kubernetes/projects/core/jita/talos-ca.sealedsecret.yaml`) holds the public Talos OS root CA (`ca.crt`) next to the jita client signing CA (`tls.crt`, `tls.key`), so `talosctl` and `jita-talos-provider` verify `apid`'s TLS chain.
- **New bootstrap objects:** Live `UpgradeK8s` syncs only bootstrap objects that already exist. If a Talos version renders a new one, the run stops before any change and a maintainer creates it. Talos 1.11.6 renders `system:talos-nodes` and created its ClusterRole and ClusterRoleBinding when the first node booted it, so that one already exists.
- **Sensitive namespaces:** Of the namespaces this runbook touches, `rook-ceph`, `loki`, `grafana`, and `argocd` are labeled `jita.axolotl.cloud/sensitive`. `pod-exec`, `pod-operator`, and `cnpg-backup` don't reach them; `namespace-admin` does, with a fresh sign-in.

______________________________________________________________________

## 1. Preflight checks (read-only)

Run all preflight checks before requesting any mutating grant. Everything except the Talos `os:reader` check runs with `devbox`'s standing read-only Kubernetes access.

### 1.1 Kubernetes nodes, API health, CSRs, and `devbox` placement

```sh
kubectl get nodes -o wide
kubectl get --raw /readyz?verbose
kubectl get csr
kubectl -n devbox get vmi devbox -o wide
kubectl -n jita get talosupgrades
```

Verify:

- All three nodes (`axolotl-0`, `axolotl-1`, `axolotl-2`) are `Ready`, schedulable, and on the same expected `OS-IMAGE` and Kubernetes `VERSION`.
- `/readyz?verbose` ends with `readyz check passed`.
- Zero CSRs are `Pending`.
- `vmi/devbox` is `Running` with `READY=True` and `LIVE-MIGRATABLE=True`. Record its current `NODENAME` so that node is scheduled last in any rolling pass.
- No `TalosUpgrade` in `jita` is active (`WaitingForApproval`, `Authorized`, `Running`) or holding an uncleared `jita.axolotl.cloud/talos-upgrade-fence` finalizer.

Check Cilium BGP peering and available node memory through Kubernetes and the Prometheus proxy:

```sh
kubectl get ciliumbgpnodeconfigs -o custom-columns='NODE:.metadata.name,PEERS:.status.bgpInstances[0].peers[*].peeringState,ADV:.status.bgpInstances[0].peers[*].routeCount[*].advertised'
kubectl get --raw '/api/v1/namespaces/monitoring/services/http:prometheus-k8s:web/proxy/api/v1/query?query=cilium_bgp_control_plane_session_state'
kubectl get --raw '/api/v1/namespaces/monitoring/services/http:prometheus-k8s:web/proxy/api/v1/query?query=node_memory_MemAvailable_bytes/1073741824'
```

Verify all three nodes have `peeringState: established` (`cilium_bgp_control_plane_session_state == 1`), `4` advertised routes each, and at least `15 GiB` of available memory per node. The four routes are the `/32` addresses of the four `LoadBalancer` Services. Cilium 1.17 and 1.18 reported `5`, because GoBGP counted the graceful restart End-of-RIB marker as a route.

### 1.2 Talos and `etcd` via `talos-cluster-reader`

Prometheus scrapes `etcd` metrics on `:2381` (`up{job="etcd"}`, `etcd_server_version`, `etcd_cluster_version`, and `etcd_server_is_leader`), but membership, alarms, and storage versions come from Talos `os:reader`:

```sh
jita run --allow-credential-env=TALOSCONFIG talos-cluster-reader 15m "Preflight Talos and etcd health checks" -- bash -euo pipefail -c '
  NODES="10.0.10.10,10.0.10.11,10.0.10.12"
  talosctl -n "$NODES" version
  talosctl -n "$NODES" services
  talosctl -n "$NODES" etcd status
  talosctl -n 10.0.10.10 etcd members
  talosctl -n "$NODES" etcd alarm list
'
```

Verify:

- All three nodes report the expected Talos version and `Healthy` services (`apid`, `etcd`, `kubelet`, `machined`, `trustd`, `udevd`).
- `etcd members` shows three voting members (`axolotl-0`, `axolotl-1`, `axolotl-2`), all `etcd status` outputs agree on the same leader and member list, and `etcd alarm list` returns no alarms.
- Do not run `talosctl health` with `os:reader`. In Talos `v1.10` (not yet rechecked on `v1.11`), `ClusterService/HealthCheck` forwards the caller's role to `/machine.MachineService/Kubeconfig` and fails mid-stream with `PermissionDenied` without `os:admin`.

### 1.3 Ceph health

```sh
kubectl -n rook-ceph get cephcluster rook-ceph
kubectl -n rook-ceph get pdb
for q in \
  'ceph_health_status' \
  'sum(ceph_osd_up)' \
  'sum(ceph_osd_in)' \
  'sum(ceph_mon_quorum_status)' \
  'sum(ceph_pg_total-ceph_pg_clean)' \
  'sum(ceph_pg_total-ceph_pg_active)' \
  'count(ceph_mgr_status==1)'; do
  echo "=== $q ==="
  kubectl get --raw "/api/v1/namespaces/monitoring/services/http:prometheus-k8s:web/proxy/api/v1/query?query=$q"
  echo
done
```

Verify:

- `CephCluster/rook-ceph` is `Ready` and `HEALTH_OK` (`ceph_health_status == 0`).
- `9` OSDs up and `9` OSDs in.
- `3` mons in quorum (`a`, `b`, `c`).
- `0` unclean PGs and `0` inactive PGs.
- `1` active mgr (with standby Ready).
- Zero temporary `rook-ceph-osd-host-*` PDBs in `rook-ceph`.

### 1.4 CloudNativePG (CNPG) databases

```sh
kubectl get clusters.postgresql.cnpg.io -A
kubectl get pods -A -l cnpg.io/instanceRole=primary -o wide
kubectl get backups.postgresql.cnpg.io -A
```

Verify:

- All six clusters (`audreyasked`, `grafana`, `immich`, `jellyseerr`, `sure`, `yonder`) show `INSTANCES=1`, `READY=1`, `STATUS=Cluster in healthy state`, and `ContinuousArchiving=True` (inspect with `kubectl get clusters.postgresql.cnpg.io -A -o jsonpath='{range .items[*]}{.metadata.namespace}{"\t"}{.status.conditions[?(@.type=="ContinuousArchiving")].status}{"\n"}{end}'`).
- Recent scheduled backups are `completed`.
- Record which node currently hosts each `postgres-1` primary pod. Together with the `etcd` leader and the `devbox` host, this sets the node order (section 2.4).

### 1.5 Argo CD

```sh
kubectl -n argocd get applications.argoproj.io
```

Always use the full resource name `applications.argoproj.io`; bare `applications` resolves to Crossplane's Entra ID CRD. Verify every application is `Synced` and `Healthy`.

### 1.6 Ambient mesh enrollment and control-plane checks

```sh
kubectl -n istio-system get deploy,ds
kubectl -n istio-ingress get deploy
kubectl -n kyverno get deploy kyverno-admission-controller
kubectl -n jita-system get deploy
```

Verify:

- The current `istiod-<revision>` Deployment (for example `istiod-1-32-2`, `2/2`), `istio-cni-node` (`3/3`), `ztunnel` (`3/3`), `axolotl-istio` (`2/2`), `axolotl-internal-istio-internal` (`2/2`), `kyverno-admission-controller` (`3/3`), `jita-controller` (`3/3`), `jita-web` (`3/3`), and `jita-talos-provider` (`1/1`, single replica, not HA) are all healthy.
- Run the ambient mesh enrollment check on all three nodes:

```sh
for pod in $(kubectl -n istio-system get pods -l k8s-app=istio-cni-node -o jsonpath='{.items[*].metadata.name}'); do
  echo "=== $pod ==="
  kubectl -n istio-system logs "$pod" | grep 'does not appear to have any assigned IPs' || true
done

for pod in $(kubectl -n istio-system get pods -l app=ztunnel -o jsonpath='{.items[*].metadata.name}'); do
  echo "=== $pod ==="
  kubectl -n istio-system logs "$pod" --since=3m | grep ':15008' | grep 'Connection refused' || true
done
```

Any pod logged with `does not appear to have any assigned IPs` and no subsequent `name=<pod>` line (`adding pod to the mesh` or `as part of snapshot`), or any live pod IP receiving `:15008` `Connection refused` in `ztunnel`, is black-holed and must be resolved before starting maintenance. (Ignore `hostNetwork: true` DaemonSets such as `node-exporter`, `rook-ceph.cephfs.csi.ceph.com-nodeplugin`, and `rook-ceph.rbd.csi.ceph.com-nodeplugin`, which log `can't find netns` and are not meshed, and ignore stale IPs that no longer belong to a live pod.)

### 1.7 Drain readiness

Run the PDB check before each node's cordon and drain, and re-check the other items if VMs or pods changed:

```sh
kubectl get pdb -A
kubectl get vm,vmi -A -o custom-columns='KIND:.kind,NS:.metadata.namespace,NAME:.metadata.name,NODE:.status.nodeName,EVICT:.spec.evictionStrategy,VM-EVICT:.spec.template.spec.evictionStrategy,LIVE-MIGRATABLE:.status.conditions[?(@.type=="LiveMigratable")].status'
kubectl get pods -A -o json | jq -r '.items[] | select(.metadata.ownerReferences == null) | [.metadata.namespace,.metadata.name,.spec.nodeName] | @tsv'
kubectl get pods -A -o json | jq -r '.items[] | select(any(.spec.volumes[]?; (.emptyDir != null) or (.local != null) or (.hostPath != null))) | [.metadata.namespace,.metadata.name,(.metadata.ownerReferences[0].kind // "none"),([.spec.volumes[] | select(.emptyDir != null or .local != null or .hostPath != null) | .name] | join(","))] | @tsv'
```

Verify:

- Every PDB that covers pods on `NODE` has `ALLOWED DISRUPTIONS` (`disruptionsAllowed`) at least `1`. Check all namespaces, not only `rook-ceph`. A single unready RGW pod (`minAvailable: 2`), MDS (`minAvailable: 1`), or mgr (`maxUnavailable: 1`) drops its PDB to `0` and stalls a drain.
- Every VM and VMI in the cluster, not only `devbox`, has `evictionStrategy: LiveMigrate` and `LiveMigratable=True`. Record each VMI's node so nodes hosting VMs are handled deliberately. A stale `Completed` virt-launcher pod can inflate node request sums; ignore it when checking capacity.
- No bare pods (pods without a controller) remain. Pods with `emptyDir` or local volumes lose that data on drain (`--delete-emptydir-data` is already used); confirm none holds data that must survive.
- Single-replica fail-closed admission webhooks are evicted together when a node drains: `cert-manager-webhook`, `cnpg-controller-manager`, `external-secrets-webhook`, `kyverno-cleanup-controller`, and the single-replica `cdi-apiserver` and `crossplane`. `jita-talos-provider` is also single-replica (not a webhook, with a ReadWriteOnce snapshot PVC and no PDB). This is a short admission gap while the replacement pods start on another node, not a drain block.
- Rook mon, OSD, crashcollector, and exporter pods use a `kubernetes.io/hostname` nodeSelector, so they stay `Pending` until the node is uncordoned. This is expected.

______________________________________________________________________

## 2. Exact `jita` requests per step

### Grant reference

Check `jita grants` before starting to confirm catalog availability. All grants below are defined in `kubernetes/projects/core/jita/accesscatalog.clusterpolicy.yaml`.

| Grant                  | Provider               | Target                           | Default / Max | Approver tier     | Purpose                                                                                       |
| ---------------------- | ---------------------- | -------------------------------- | ------------- | ----------------- | --------------------------------------------------------------------------------------------- |
| `pod-operator`         | `kubernetes`           | Namespace (everyday)             | `30m` / `4h`  | `approvers`       | Restart black-holed pods; delete a CNPG `postgres-1` pod if a drain can't evict it            |
| `cnpg-backup`          | `kubernetes`           | Namespace (everyday)             | `15m` / `1h`  | `approvers`       | Create manual CNPG `Backup` objects                                                           |
| `devbox-migrate`       | `kubernetes`           | Namespace (`devbox` only)        | `15m` / `1h`  | `approvers`       | Create `VirtualMachineInstanceMigration` for `vmi/devbox` only                                |
| `namespace-admin`      | `kubernetes`           | Namespace (includes `sensitive`) | `1h` / `4h`   | `admin-approvers` | `ceph` commands in `rook-ceph`, pod restarts in `sensitive` namespaces                        |
| `node-maintainer`      | `kubernetes`           | None                             | `30m` / `2h`  | `admin-approvers` | `kubectl cordon`, `kubectl drain`, and `kubectl uncordon` (uses `pods/eviction`, honors PDBs) |
| `cluster-admin`        | `kubernetes`           | None                             | `15m` / `1h`  | `admin-approvers` | Apply an app's CRDs when Argo CD can't compare the app (section 2.11)                         |
| `talos-cluster-reader` | `talos` (`cert`)       | None                             | `15m` / `30m` | `approvers`       | `os:reader` diagnostics (`version`, `services`, `etcd status/members`, `dmesg`)               |
| `talos-etcd-snapshot`  | `talos` (`controller`) | `<tu>@<uid>`                     | `15m` / `30m` | `admin-approvers` | Controller-managed single-node `EtcdSnapshot`                                                 |
| `talos-reboot`         | `talos` (`controller`) | `<tu>@<uid>`                     | `15m` / `1h`  | `admin-approvers` | Controller-managed single-node `Reboot` (`default` or `powercycle`)                           |
| `talos-upgrade-os`     | `talos` (`controller`) | `<tu>@<uid>`                     | `30m` / `2h`  | `admin-approvers` | Controller-managed single-node `UpgradeOS` (pinned Secure Boot schematic, `maxMinorStep: 1`)  |
| `talos-upgrade-k8s`    | `talos` (`controller`) | `<tu>@<uid>`                     | `30m` / `2h`  | `admin-approvers` | Controller-managed `UpgradeK8s`: control plane, kubelets, then bootstrap manifests (CoreDNS)  |
| `talos-rollback`       | `talos` (`controller`) | `<tu>@<uid>`                     | `30m` / `1h`  | `admin-approvers` | Controller-managed single-node `Rollback` to the Talos version before an `UpgradeOS`          |
| `talos-clear-fence`    | `talos` (`controller`) | `<tu>@<uid>`                     | `15m` / `30m` | `admin-approvers` | Human-approved `ClearFence` to release a held dispatch fence                                  |
| `talos-break-glass`    | `talos` (`cert`)       | None                             | `10m` / `15m` | `admin-approvers` | `os:admin` certificate for incidents (section 2.9) and `etcd` pins (section 2.10)             |

`admin-approvers` requires a fresh Entra ID sign-in (`auth_time` within 5 minutes). One sign-in covers every request approved within those 5 minutes, so file the requests a step needs together (for example, a node's `talos-break-glass`, `node-maintainer`, and `namespace-admin` requests) and let the user approve them in one sitting.

A request that isn't approved within 1 hour expires. Each step in this runbook leaves the cluster in a safe state while it waits, including a mixed-version cluster in the middle of a pass, so request the step again when the user is ready. If the same step expires twice, stop and reschedule with the user instead of requesting it in a loop.

### Tier 2 `TalosUpgrade` request pattern

Every controller-mode Talos operation follows the same four steps:

1. Fetch the `devbox` `ServiceAccount` UID (must match `request.userInfo.uid` at admission):
   ```sh
   REQ_UID=$(kubectl auth whoami -o jsonpath='{.status.userInfo.uid}')
   ```
2. Create an immutable `TalosUpgrade` in namespace `jita` (with `spec.requester`, `spec.requesterUID`, `spec.operation`, `spec.nodes` as required, and the matching operation block; never set `metadata.ownerReferences`) and read its UID:
   ```sh
   TU_UID=$(kubectl -n jita get talosupgrade "$TU_NAME" -o jsonpath='{.metadata.uid}')
   ```
3. Request the matching controller-mode grant pinning `"${TU_NAME}@${TU_UID}"`:
   ```sh
   jita request <grant> "${TU_NAME}@${TU_UID}" <duration> "<reason>"
   ```
   For `ClearFence`, `jita-talos-provider` automatically gathers read-only evidence (`status.clearFence`) while the `AccessRequest` is `Pending`. `jita-web` blocks approval until that evidence is populated and binds it into `planDigest`.
4. Wait for `TalosUpgrade.status.phase` to reach a terminal state (`Succeeded`, `Failed`, or `Cancelled`), then release the `AccessRequest`:
   ```sh
   kubectl -n jita get talosupgrade "$TU_NAME" -o jsonpath='{.status.phase}{"\t"}{.status.message}{"\n"}'
   jita release <request-name>
   ```

Do not release an active Tier 2 `AccessRequest` while `TalosUpgrade` is `Running` unless deliberately aborting. Releasing early cancels the controller and, if a mutating RPC was already dispatched, leaves an active dispatch fence requiring `ClearFence`.

______________________________________________________________________

### 2.1 `os:reader` diagnostics

Use `jita run` so `jita` writes the short-lived `talosconfig` to a `0600` file in a `0700` temporary directory, wipes it on exit, and releases the grant automatically. Pass `--allow-credential-env=TALOSCONFIG` to export `TALOSCONFIG`, or pass `--talosconfig "$JITA_CREDENTIAL_FILE"` to `talosctl`.

- **Grant:** `talos-cluster-reader`
- **Duration:** `15m` (increase to `30m` only if actively troubleshooting)
- **Reason:** `"Read-only Talos and etcd diagnostics on axolotl-0, axolotl-1, and axolotl-2"`

```sh
jita run --allow-credential-env=TALOSCONFIG talos-cluster-reader 15m \
  "Read-only Talos and etcd diagnostics on axolotl-0, axolotl-1, and axolotl-2" -- \
  talosctl -n 10.0.10.10,10.0.10.11,10.0.10.12 etcd status
```

Useful read-only commands under `os:reader`: `version`, `services`, `etcd status`, `etcd members`, `etcd alarm list`, `dmesg`, `logs <service>`, `time`, and `get <NonSensitive-resource>`. Do not run `talosctl health` (fails on `Kubeconfig` with `PermissionDenied`).

______________________________________________________________________

### 2.2 `etcd` snapshot

Always take a fresh `etcd` snapshot before a Talos OS upgrade or a live Kubernetes upgrade. `EtcdSnapshot` takes exactly one control-plane node and writes an atomic `0600` file inside `/var/lib/jita-talos-provider/etcd-snapshots` (the `jita-talos-etcd-snapshots` PVC in `jita-system`, capped at `2 GiB`). Raw snapshot bytes are never returned to `devbox`.

- **Grant:** `talos-etcd-snapshot`
- **Target:** `"${TU_NAME}@${TU_UID}"`
- **Duration:** `15m`
- **Reason:** `"Pre-maintenance etcd snapshot from axolotl-0"`

```sh
REQ_UID=$(kubectl auth whoami -o jsonpath='{.status.userInfo.uid}')
TU_NAME="etcd-snapshot-$(date -u +%Y%m%d-%H%M%S)"
kubectl create -f - <<EOF
apiVersion: jita.axolotl.cloud/v1alpha1
kind: TalosUpgrade
metadata:
  name: ${TU_NAME}
  namespace: jita
spec:
  requester:
    namespace: devbox
    name: devbox
  requesterUID: ${REQ_UID}
  operation: EtcdSnapshot
  nodes:
    - axolotl-0
  etcdSnapshot: {}
EOF

TU_UID=$(kubectl -n jita get talosupgrade "$TU_NAME" -o jsonpath='{.metadata.uid}')
jita request talos-etcd-snapshot "${TU_NAME}@${TU_UID}" 15m \
  "Pre-maintenance etcd snapshot from axolotl-0"
```

Wait until `status.phase == Succeeded`, verify `status.etcdSnapshot` reports `node`, non-zero `sizeBytes`, `sha256`, and `fileName`, confirm `metadata.finalizers` no longer contains `jita.axolotl.cloud/talos-upgrade-fence`, and release the `AccessRequest`:

```sh
kubectl -n jita get talosupgrade "$TU_NAME" -o jsonpath='{.status.phase}{"\t"}{.status.etcdSnapshot}{"\n"}'
jita release <request-name>
```

These snapshots are local: they live in Ceph and don't survive losing it. Maintainers prune old files from the `jita-talos-etcd-snapshots` PVC in `jita-system`.

The `talos-backup` CronJob takes a snapshot at 00:17, 06:17, 12:17, and 18:17 UTC, compresses it with zstd, encrypts it with age to the maintainer's recipients, and uploads it to the `axolotl-talos-backups` bucket on the private RGW. The bucket has versioning and a 14-day COMPLIANCE object lock: for 14 days, no S3 client, including the job's own key, can delete or overwrite an uploaded version. Lifecycle then adds a delete marker and removes the version once it has been noncurrent for a day; RGW runs lifecycle as a background pass, so reclamation happens some time after those dates, not at them. The job uploads as a separate RGW user, `axolotl-talos-backups-writer`, which the bucket policy limits to uploading under `axolotl/` and aborting its own uploads: it can't change the lock, the lifecycle rules, or the policy, and it can't list, read, or delete objects. The bucket owner's keys, which can change all of those, stay out of every pod. The lock protects the versions the bucket already holds, not availability: a new upload under an existing key hides the old version from a plain read, and the owner can change the default retention for future uploads. These are encrypted snapshots in the same Ceph cluster, not off-site copies: none leaves the site until RGW multisite replication or another off-site target exists and a copy there has been restored successfully. `TalosBackupStale` fires when no upload has succeeded in 14 hours, and `TalosBackupCronJobMissing` when the CronJob is gone.

No namespaced jita grant reaches the protected `talos-backup` namespace, so an extra run before maintenance takes `cluster-admin`, which needs a fresh sign-in. Reading the etcd revision and waiting only need the read-only account. Read the revision first: the snapshot must be at least that new.

```sh
JOB="pre-maint-$(date -u +%Y%m%d-%H%M)"
FLOOR=$(kubectl get --raw '/api/v1/namespaces?limit=1' | jq -er '.metadata.resourceVersion | select(test("^[1-9][0-9]*$"))')
echo "JOB=$JOB FLOOR=${FLOOR:?no etcd revision}"
jita run cluster-admin 15m "Pre-maintenance talos-backup run" -- \
  kubectl -n talos-backup create job --from=cronjob/talos-backup "$JOB"
kubectl -n talos-backup wait --for=condition=Complete --timeout=10m "job/$JOB"
```

`Complete` alone isn't a usable recovery point. With `backoffLimit: 2`, a failed attempt can log a key before its upload fails, and `kubectl logs job/…` can pick that attempt's pod. Record `JOB` and `FLOOR` in the maintenance log under `/home` and hand both to a maintainer, who runs `talos/verify-talos-backup.sh job <age-identity> "$JOB" "$FLOOR"` on a workstation (below). Don't start maintenance that relies on this run until the maintainer reports its `verified copy:` line. If the wait times out, the Job fails, or the script fails, stop and report; don't retry in a loop. Maintenance that relies only on the jita snapshot above doesn't wait for this.

#### Verified copies and restores (maintainers only)

Agents never decrypt or restore etcd snapshots. `talos/verify-talos-backup.sh` runs on a maintainer's workstation with an admin kubeconfig, and reads the bucket owner's RGW keys from `talos-backup`.

**Once, after the bucket exists:** `talos/verify-talos-backup.sh setup` turns on versioning and the 14-day COMPLIANCE default retention, which an ObjectBucketClaim can't set, and fails unless RGW returns the claim's lifecycle rules and bucket policy: current versions expire after 14 days, noncurrent versions after 1 day with no `NewerNoncurrentVersions` keep-count, and incomplete multipart uploads after 1 day, and the policy is the one `talos-backups-bucket` declares. It's COMPLIANCE because the bucket owner can bypass GOVERNANCE. Neither can be turned off afterward. Uploads from before it have no lock, and the script rejects them.

**Checking for drift.** Rook sets the lifecycle rules and the policy when it reconciles the claim, but doesn't watch for changes made in RGW, and only the owner's keys can read the lock configuration, so no alert covers these. `talos/verify-talos-backup.sh check` reads versioning, the default retention, the lifecycle rules, and the policy, compares them with the values `setup` checks, and changes nothing. Run it monthly and before each Talos or Kubernetes upgrade; `job` runs the same checks before each verified copy. If it fails, treat the owner's keys as compromised: rotate them, rerun `setup`, and make a verified copy of the next run.

**What the bucket shows.** RGW, not the job, assigns each upload its version ID and `LastModified`, and the lock keeps that version's bytes unchanged for 14 days. Matching them against the Job's pod is correlation, not authorship: talos-backup v0.1.0 logs the key before uploading and discards the upload's response, so it records no digest or version ID, and etcd's sha256 trailer has no key. Anyone with the writer's or the owner's RGW keys and the age recipient can upload an object that decrypts and restores cleanly, or upload an old one again under a new name.

**Making a verified copy.** `talos/verify-talos-backup.sh job <age-identity> <job> <min-revision>` stops at the first of these checks that fails:

1. `<min-revision>` is a positive decimal without leading zeros, at most `9007199254740991` (2^53 − 1, the largest integer jq handles exactly). The script compares revisions as decimal strings, never with shell arithmetic.
2. `<job>` is a Job name. One `kubectl get job` request, whose exit status is checked, shows the Job `Complete` and not `Failed`, with its UID. Exactly one `Succeeded` pod has that UID as its controller owner, and that pod's `talos-backup` container exited 0, started no later than it finished, and didn't finish in the future. The pod's UID is checked again before and after reading the container's log, which gives the key and raw size.
3. The script starts its own port-forward on a free loopback port, waits for that process to report its listener, sends the AWS CLI's requests to it directly, without any proxy from the environment, and checks that the process is still running after the signed requests. The bucket has versioning, the COMPLIANCE default retention, the lifecycle rules, and the declared policy, as `check` verifies. The key has exactly one version and no delete marker in an untruncated listing, RGW's `LastModified` for it falls within the container's run as the kubelet recorded it (within 60 seconds), and that version is locked in COMPLIANCE mode for at least 14 days from `LastModified`. Its lock must end more than 60 seconds after the workstation's clock, read when the retention is checked and again just before the record is written.
4. The downloaded version decrypts and decompresses to the logged raw size, its etcd revision is at least `<min-revision>`, and `etcdutl snapshot restore` succeeds without `--skip-hash-check`, which verifies the sha256 trailer.

It then writes the ciphertext and a one-line `.record` (Job and pod UIDs, key, version ID, `LastModified`, retain-until date, size, ciphertext sha256, revision, and floor) into the current directory. The record binds the bytes RGW returned for the recorded version ID to this verification; RGW's `LastModified` is consistent with the identified run, but doesn't show that the Job wrote those bytes. Keep both files off the cluster, apart from the age identity, and protect the record as well as the ciphertext: a hash next to the file it describes isn't authentication if both can be replaced. The floor comes from outside the bucket: for a Job you start, the etcd revision read just before starting it, as above, including the first run; for a scheduled Job, the revision in the newest earlier record. Either is a lower bound, not proof of the cluster's state at upload time. Make a verified copy of the first manual run and of the first scheduled run while their pods' logs still exist (the CronJob keeps three successful Jobs), before each Talos or Kubernetes upgrade, and in each restore drill. `talos/verify-talos-backup-test.sh` runs the script against stubbed tools.

**Restoring.** Use the newest verified copy, made and kept independently, from before any suspected compromise of `talos-backup`, its image or node, the RGW keys, Rook, RGW, Ceph, Kubernetes or Argo CD admin access, or the workstation and media that hold the records. For 14 days, the bucket holds the same bytes at the recorded version ID (`aws s3api get-object --version-id`); after that, only the kept ciphertext does. Check and decrypt it into a private directory:

```sh
talos/verify-talos-backup.sh copy <age-identity> axolotl-<timestamp>.snap.zst.age <private-dir>/db.snapshot
```

That copies the ciphertext and its record into a private directory once, checks those bytes against the sha256 in the record, decrypts the same bytes, and checks the revision and the etcd hash. Restore with `talosctl bootstrap --recover-from <private-dir>/db.snapshot`, never with `--recover-skip-hash-check`, and delete the plaintext afterward. The script's local `etcdutl` restore checks integrity; it isn't a recovery drill, which restores Talos on an isolated target. A jita snapshot is a second source with a separate writer; its `TalosUpgrade` `status.etcdSnapshot.sha256` serves as its record, if it was copied off the cluster. Its PVC is in the same Ceph cluster as the bucket, so neither it nor RGW is a separate failure domain.

A bucket object without a record is unverified. Use one only if no verified copy is acceptable, after checking at least that its key has one version with a COMPLIANCE lock, its `LastModified` is minutes after a scheduled slot, and its revision is higher than the newest record's. Write that decision into the incident record.

**What's left.** A writer compromised at upload time can store a validly encrypted snapshot of untrusted cluster state that passes every check: whoever controls the `talos-backup` pod while it runs (through its image, its node, or write access to the namespace) chooses the key, the upload time, and the bytes, writes the log line, can fabricate the revision embedded in the snapshot, and can recompute the etcd trailer. RGW v19.2.3 doesn't check separate permissions for retention, legal-hold, or ACL headers on an upload, so that writer can also set them on its own uploads, for example a long retention that fills the 20G quota and stops the backups (`TalosBackupStale` fires). A verified copy shows that RGW held those bytes at the recorded version ID, with a `LastModified` consistent with that Job's run, that they haven't changed since, and that their embedded revision is at least the floor. It doesn't show that the Job wrote them, or that the job was honest. The maintainer accepts that risk. The trust it rests on goes beyond the image: the uploader's node, Kubernetes and Argo CD admins, RGW and Ceph (whose administrators can change RADOS objects below the lock), and the workstation and offline media that hold the records. The digest-pinned image, the missing Kubernetes token, the protected namespace, and the network policy make a compromise less likely; if one is suspected, restore from a verified copy made and kept independently before it.

______________________________________________________________________

### 2.3 Single-node reboot

`TalosUpgrade` `Reboot` calls `MachineService/Reboot` directly and does **not** cordon or drain Kubernetes nodes. Always prepare Ceph, move `devbox` if needed, and cordon and drain with `node-maintainer` before rebooting.

Set `NODE` (e.g., `axolotl-2`) and `MODE` (`default` uses `kexec` when possible; `powercycle` performs a full UEFI/POST reset and is allowed by `talos-reboot`).

#### Step 1: Migrate `devbox` (only if `vmi/devbox` runs on `NODE`)

Check `kubectl -n devbox get vmi devbox -o jsonpath='{.status.nodeName}'`. If it equals `NODE`, migrate `devbox` explicitly before cordoning `NODE` using `devbox-migrate` (which is restricted to creating `VirtualMachineInstanceMigration` objects for `vmi/devbox` in namespace `devbox`).

- **Grant:** `devbox-migrate`
- **Target:** `devbox`
- **Duration:** `15m`
- **Reason:** `"Live-migrate devbox off <NODE> before reboot"`

```sh
jita run devbox-migrate devbox 15m "Live-migrate devbox off ${NODE} before reboot" -- \
  kubectl -n devbox create -f - <<EOF
apiVersion: kubevirt.io/v1
kind: VirtualMachineInstanceMigration
metadata:
  generateName: devbox-migrate-
  namespace: devbox
spec:
  vmiName: devbox
EOF
```

Wait for the `VirtualMachineInstanceMigration` to reach `Succeeded`, and verify `vmi/devbox` reports `status.nodeName != ${NODE}` with `Ready=True`, `LiveMigratable=True`, and `AgentConnected=True`. (If the migration fails or exceeds 10 minutes, stop and ask the user.)

#### Step 2: Ceph maintenance prep

Turn off the Ceph balancer and set `noout`. Leaving the balancer on during a node reboot caused ~300 GiB of reshuffling in prior maintenance, and Rook's per-host `noout` expires after `osdMaintenanceTimeout: 30` minutes. In a rolling pass (sections 2.4 and 2.10), do this once before the first node and keep both for the whole pass.

- **Grant:** `namespace-admin` (`rook-ceph` is `sensitive`)
- **Target:** `rook-ceph`
- **Duration:** `15m`
- **Reason:** `"Disable Ceph balancer and set noout before rebooting <NODE>"`

```sh
jita run namespace-admin rook-ceph 15m \
  "Disable Ceph balancer and set noout before rebooting ${NODE}" -- \
  bash -euo pipefail -c '
    kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph status
    kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph balancer off
    kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph osd set noout
  '
```

#### Step 3: Cordon and drain `NODE`

All six CNPG clusters (`audreyasked`, `grafana`, `immich`, `jellyseerr`, `sure`, `yonder`) run a single instance with `enablePDB: false`, so there's no primary `PodDisruptionBudget` and `kubectl drain` evicts each primary like any other pod. The primary gets its full termination grace and CNPG's smart shutdown, then restarts on another node: a database outage of a minute or two each, up to about four if smart shutdown waits its full 180 seconds for clients to disconnect. Before that setting, every primary had to be deleted by hand with its own grant.

1. Request `node-maintainer` and cordon `NODE`. In a rolling pass where at least one other node is already upgraded and `NODE` has CNPG primaries, also cordon the other nodes that haven't been upgraded yet (`PENDING_NODES`), so the primaries restart on an upgraded node instead of moving again later. Otherwise leave `PENDING_NODES` empty: on the first node of a pass, cordoning them would leave no node to schedule on, which is one reason to pick a first node with no primaries.
   - **Grant:** `node-maintainer`
   - **Duration:** `1h` (long enough to also cover the uncordon in Step 5)
   - **Reason:** `"Cordon <NODE> (and <PENDING_NODES> while CNPG primaries move), drain <NODE> before reboot, then uncordon"`
   ```sh
   jita request node-maintainer 1h \
     "Cordon ${NODE} (and ${PENDING_NODES} while CNPG primaries move), drain ${NODE} before reboot, then uncordon"
   kubectl cordon "${NODE}" ${PENDING_NODES}
   ```
2. Confirm the CNPG clusters still have no primary PDB (`kubectl get pdb -A -l cnpg.io/cluster` lists none). If one does, its drain blocks; delete that primary with `pod-operator` (`namespace-admin` for `grafana`) instead.
3. Re-run the Section 1.7 PDB and drain-readiness checks for `NODE`. Then run a normal drain using the active `node-maintainer` grant. Never pass `--disable-eviction`, because that bypasses Rook's OSD PDBs:
   ```sh
   kubectl drain "${NODE}" --ignore-daemonsets --delete-emptydir-data --timeout=10m
   ```
   Wait until each evicted `postgres-1` runs `Ready` on another node and its cluster reports `Cluster in healthy state` (`kubectl get pods -A -l cnpg.io/instanceRole=primary -o wide` and `kubectl get clusters.postgresql.cnpg.io -A`), then uncordon the pending nodes: `if [ -n "${PENDING_NODES}" ]; then kubectl uncordon ${PENDING_NODES}; fi`. Verify all non-DaemonSet pods have left `NODE`. Rook mon, OSD, crashcollector, and exporter pods use a hostname nodeSelector and stay `Pending` until uncordon, as may three-replica hard anti-affinity pods. Keep `node-maintainer` for the uncordon in Step 5 if it has time left; otherwise release it with `jita release <request-name>`.

#### Step 4: Reboot `NODE` via `TalosUpgrade`

- **Grant:** `talos-reboot`
- **Target:** `"${TU_NAME}@${TU_UID}"`
- **Duration:** `30m`
- **Reason:** `"Reboot <NODE> (<MODE>)"`

```sh
REQ_UID=$(kubectl auth whoami -o jsonpath='{.status.userInfo.uid}')
TU_NAME="reboot-${NODE}-$(date -u +%Y%m%d-%H%M%S)"
kubectl create -f - <<EOF
apiVersion: jita.axolotl.cloud/v1alpha1
kind: TalosUpgrade
metadata:
  name: ${TU_NAME}
  namespace: jita
spec:
  requester:
    namespace: devbox
    name: devbox
  requesterUID: ${REQ_UID}
  operation: Reboot
  nodes:
    - ${NODE}
  reboot:
    mode: ${MODE}
EOF

TU_UID=$(kubectl -n jita get talosupgrade "$TU_NAME" -o jsonpath='{.metadata.uid}')
jita request talos-reboot "${TU_NAME}@${TU_UID}" 30m "Reboot ${NODE} (${MODE})"
```

Wait until `TalosUpgrade` reaches `Succeeded` (the controller verifies a new boot ID on the same node identity, healthy Talos services, etcd quorum, and Kubernetes node `Ready`), then run `jita release <request-name>`.

#### Step 5: Uncordon, verify, and restore Ceph

1. Uncordon `NODE`, with the Step 3 `node-maintainer` request if it's still active (then release it), or a new one:
   - **Grant:** `node-maintainer`
   - **Duration:** `15m`
   - **Reason:** `"Uncordon <NODE> after reboot"`
   ```sh
   jita run node-maintainer 15m "Uncordon ${NODE} after reboot" -- kubectl uncordon "${NODE}"
   ```
2. Run the between-node checks in Section 3 (ambient mesh, BGP, CSI/Loki, 3-replica workloads, CNPG, Argo CD, and `etcd`).
3. Unset Ceph `noout`, wait for 100% `active+clean` PGs and zero `rook-ceph-osd-host-*` PDBs, run `ceph mgr fail` if RGW pods restarted on `NODE`, and re-enable the Ceph balancer. In a rolling pass, do this only after the last node:
   - **Grant:** `namespace-admin`
   - **Target:** `rook-ceph`
   - **Duration:** `15m`
   - **Reason:** `"Unset Ceph noout and re-enable balancer after <NODE> reboot"`
   ```sh
   jita run namespace-admin rook-ceph 15m \
     "Unset Ceph noout and re-enable balancer after ${NODE} reboot" -- \
     bash -euo pipefail -c '
       kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph osd unset noout
       kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph status
     '
   ```
   Once Prometheus confirms `sum(ceph_pg_total - ceph_pg_clean) == 0`, `sum(ceph_pg_total - ceph_pg_active) == 0`, and `kubectl -n rook-ceph get pdb` shows no `rook-ceph-osd-host-*` PDBs, run `ceph balancer on` (and `ceph mgr fail` if active mgr logs report stale RGW IPs).

______________________________________________________________________

### 2.4 Talos OS upgrade (one node at a time)

Rules for rolling Talos OS upgrades:

- Upgrade Talos OS and Kubernetes in separate passes. Finish all three nodes on the target Talos version and confirm full cluster health before starting `UpgradeK8s`.
- Step at most one minor version at a time (e.g., `v1.11.x` to `v1.12.x`; enforced by `maxMinorStep: 1`). Confirm `talos/controlplane-patch-x.yaml` preserves `/etc/cri/conf.d/20-customization.part` (`device_ownership_from_security_context = true`) if machine configs are updated.
- Create one `TalosUpgrade` per node (`nodes: [<node>]`) so each node gets its own human approval and full drain, uncordon, Ceph, and ambient-mesh gate between nodes.
- Keep `etcd` pinned (`cluster.etcd.image`) through an OS pass so the OS upgrade doesn't also change `etcd`, and move `etcd` in its own pass (section 2.10).
- Choose the node order from `etcd` leadership, the `devbox` host, and CNPG primary placement (sections 1.2, 1.1, and 1.4). The first node is a canary: not the `etcd` leader, not the `devbox` host, and no CNPG primaries. The `devbox` host and the `etcd` leader go last. Recheck before each node, because leadership and primaries move during a pass.
- Keep `noout` set and the Ceph balancer off for the whole pass.

#### Before the first node

1. Complete Section 1 preflight checks.
2. Take a fresh `EtcdSnapshot` (Section 2.2).
3. Run Ceph prep once (Section 2.3, Step 2; `"Disable Ceph balancer and set noout before rolling Talos OS upgrade"`): `ceph balancer off` and `ceph osd set noout`.

#### Repeat for each node `NODE`

1. If `vmi/devbox` is on `NODE`, live-migrate it off `NODE` first using `devbox-migrate` (Section 2.3, Step 1).
2. Re-run the Section 1.7 PDB and drain-readiness checks for `NODE`. Cordon `NODE` (and the nodes not yet upgraded, if an upgraded node can take the CNPG primaries), drain `NODE` without `--disable-eviction`, and uncordon those nodes once the evicted primaries are `Ready` (Section 2.3, Step 3; reason `"Cordon and drain <NODE> before Talos upgrade to <TARGET_TAG>"`).
   - Even though Talos `MachineService/Upgrade` attempts a drain with a 5-minute timeout, pre-draining keeps the CNPG primaries' graceful shutdown and the drain checks under our control.
3. Create a single-node `UpgradeOS` `TalosUpgrade` using the pinned Secure Boot schematic (no `@sha256:...` digest; the controller enforces `Preserve: true`, `Stage: false`, `Force: false`, `allowedImagePattern`, `maxMinorStep: 1`, and etcd quorum):
   - **Grant:** `talos-upgrade-os`
   - **Target:** `"${TU_NAME}@${TU_UID}"`
   - **Duration:** `45m`
   - **Reason:** `"Upgrade Talos OS on <NODE> to <TARGET_TAG>"`
   ```sh
   REQ_UID=$(kubectl auth whoami -o jsonpath='{.status.userInfo.uid}')
   IMAGE="factory.talos.dev/metal-installer-secureboot/376567988ad370138ad8b2698212367b8edcb69b5fd68c80be1f2ec7d603b4ba:${TARGET_TAG}"
   TU_NAME="upgrade-os-${NODE}-$(date -u +%Y%m%d-%H%M%S)"
   kubectl create -f - <<EOF
   apiVersion: jita.axolotl.cloud/v1alpha1
   kind: TalosUpgrade
   metadata:
     name: ${TU_NAME}
     namespace: jita
   spec:
     requester:
       namespace: devbox
       name: devbox
     requesterUID: ${REQ_UID}
     operation: UpgradeOS
     nodes:
       - ${NODE}
     upgradeOS:
       image: ${IMAGE}
       rebootMode: default
   EOF

   TU_UID=$(kubectl -n jita get talosupgrade "$TU_NAME" -o jsonpath='{.metadata.uid}')
   jita request talos-upgrade-os "${TU_NAME}@${TU_UID}" 45m \
     "Upgrade Talos OS on ${NODE} to ${TARGET_TAG}"
   ```
   Wait until `status.phase == Succeeded` (and record `${TU_NAME}` in `/home`), then run `jita release <request-name>`.
4. Uncordon `NODE`. If the `node-maintainer` grant from Step 2 is still active, run `kubectl uncordon "${NODE}"` and then `jita release <request-name>`. Otherwise request a short one:
   ```sh
   jita run node-maintainer 15m "Uncordon ${NODE} after Talos upgrade to ${TARGET_TAG}" -- \
     kubectl uncordon "${NODE}"
   ```
5. Complete every between-node gate in Section 3, with `noout` still set (including 100% `active+clean` PGs and zero `rook-ceph-osd-host-*` PDBs), and confirm `etcd_server_version` still shows the pinned version on all three members. If RGW pods restarted on `NODE`, run `ceph mgr fail` (`namespace-admin` in `rook-ceph`, `15m`).

#### After the final node

- Request `namespace-admin` in `rook-ceph` (`15m`, `"Unset Ceph noout, re-enable the balancer, and confirm final health after Talos OS upgrade"`), run `ceph osd unset noout`, wait for 100% `active+clean` PGs, run `ceph balancer on`, and confirm `ceph status` shows `HEALTH_OK`.
- Verify all three nodes show `<TARGET_TAG>` in `kubectl get nodes -o wide`, all Argo CD apps are `Synced`/`Healthy`, and `curl --cacert /etc/ssl/certs/ca-certificates.crt https://axolotl.cloud` returns `200`.

______________________________________________________________________

### 2.5 Kubernetes upgrade (`UpgradeK8s`)

Prerequisites:

- All three nodes are healthy on the target Talos version.
- Addon compatibility for the target Kubernetes minor version (one minor step only, e.g., `v1.34.13` to `v1.35.x`) has been verified across KubeVirt, CDI, Cilium, Istio, Rook, Kyverno, Argo CD, and CNPG.
- Preflight checks (Section 1) pass and a fresh `EtcdSnapshot` (Section 2.2) has been taken.

A live run upgrades `kube-apiserver`, `kube-controller-manager`, `kube-scheduler`, and every kubelet one at a time, then syncs the Talos bootstrap manifests (CoreDNS and bootstrap RBAC) under the dedicated `jita-talos-manifest-sync` identity, then waits for CoreDNS and the cluster to converge. Before touching anything, it refuses to start if fewer than 15 minutes of the grant remain, if the `jita-talos-provider-manifest-sync` admission policy is missing or changed, if Talos renders an object jita doesn't sync, or if a field changed outside Talos differs from the Talos render. A same-version live run syncs only the manifests, which is how to update CoreDNS after a Talos OS upgrade.

A live run also fails, before it takes the fence, while any Node carries the `jita.axolotl.cloud/maintenance-cordon` annotation, which a stopped `NodeMaintenance` run leaves on the node it cordoned. `status.message` names the node. Once that node has recovered, is uncordoned, and no longer carries the marker, file a new request.

#### Step 1: Dry-run (`dryRun: true`)

`dryRun: true` runs strictly read-only with `os:reader` and `PrePullImages: false`, leaves no dispatch fence, and records the upgrade summary in `status.message`.

- **Grant:** `talos-upgrade-k8s`
- **Target:** `"${TU_NAME}@${TU_UID}"`
- **Duration:** `15m`
- **Reason:** `"Dry-run Kubernetes upgrade to <TARGET_K8S_VERSION>"`

```sh
REQ_UID=$(kubectl auth whoami -o jsonpath='{.status.userInfo.uid}')
TU_NAME="upgrade-k8s-dryrun-$(date -u +%Y%m%d-%H%M%S)"
kubectl create -f - <<EOF
apiVersion: jita.axolotl.cloud/v1alpha1
kind: TalosUpgrade
metadata:
  name: ${TU_NAME}
  namespace: jita
spec:
  requester:
    namespace: devbox
    name: devbox
  requesterUID: ${REQ_UID}
  operation: UpgradeK8s
  upgradeK8s:
    toVersion: ${TARGET_K8S_VERSION}
    dryRun: true
EOF

TU_UID=$(kubectl -n jita get talosupgrade "$TU_NAME" -o jsonpath='{.metadata.uid}')
jita request talos-upgrade-k8s "${TU_NAME}@${TU_UID}" 15m \
  "Dry-run Kubernetes upgrade to ${TARGET_K8S_VERSION}"
```

Wait for `status.phase == Succeeded`, check that `status.message` plans the expected component and kubelet versions on all three nodes, and run `jita release <request-name>`. The dry run doesn't check the bootstrap manifests or report the CNI or `kube-proxy` settings, so also confirm that `kubectl -n kube-system get ds kube-proxy` returns `NotFound`. If the dry-run reports unexpected changes or errors, stop and ask the user.

#### Step 2: Live run (`dryRun: false`)

- **Grant:** `talos-upgrade-k8s`
- **Target:** `"${TU_NAME}@${TU_UID}"`
- **Duration:** `1h`
- **Reason:** `"Upgrade Kubernetes to <TARGET_K8S_VERSION>"`

```sh
REQ_UID=$(kubectl auth whoami -o jsonpath='{.status.userInfo.uid}')
TU_NAME="upgrade-k8s-$(date -u +%Y%m%d-%H%M%S)"
kubectl create -f - <<EOF
apiVersion: jita.axolotl.cloud/v1alpha1
kind: TalosUpgrade
metadata:
  name: ${TU_NAME}
  namespace: jita
spec:
  requester:
    namespace: devbox
    name: devbox
  requesterUID: ${REQ_UID}
  operation: UpgradeK8s
  upgradeK8s:
    toVersion: ${TARGET_K8S_VERSION}
    dryRun: false
EOF

TU_UID=$(kubectl -n jita get talosupgrade "$TU_NAME" -o jsonpath='{.metadata.uid}')
jita request talos-upgrade-k8s "${TU_NAME}@${TU_UID}" 1h \
  "Upgrade Kubernetes to ${TARGET_K8S_VERSION}"
```

Wait until `status.phase == Succeeded` (the controller polls convergence across every kubelet, control-plane static pod, and CoreDNS before marking `Succeeded` and releasing the fence), then run `jita release <request-name>`.

If the run ends `Failed` or `Cancelled` after the manifest sync started, `status.message` usually lists the objects it changed and the ones whose outcome is unknown. A failure in the final convergence wait may not list them. Then:

1. Check DNS (`kubectl -n kube-system get deploy coredns`, and a lookup from a pod), then read each listed object (the CoreDNS ConfigMap, Deployment, Service, and ServiceAccount, and the bootstrap ClusterRoles and ClusterRoleBindings) and compare it with what the run intended.
2. Check whether the fence is actually held (`kubectl -n jita get talosupgrade "$TU_NAME" -o jsonpath='{.metadata.finalizers}'`). A run whose first write was rejected outright can release its own fence.
3. Report to the user. If DNS is degraded and rerunning isn't clearly safe, stop: a maintainer restores the previous manifests.
4. Otherwise clear the fence if it's held (section 2.7), confirm the control plane and kubelets already run the target version, and rerun a live `UpgradeK8s` with that version to finish the manifest sync.

Run post-upgrade checks:

- `kubectl get nodes -o wide` (all three `Ready` on `<TARGET_K8S_VERSION>`), `/readyz?verbose`, `kubectl get csr` (0 `Pending`), `kubectl logs` on all three nodes.
- `os:reader` check (`talosctl services`, `etcd status`, `etcd members`).
- Argo CD (`applications.argoproj.io` all `Synced`/`Healthy`), CNPG (all 6 healthy + `ContinuousArchiving=True`; if a nightly backup failed during the window, request `cnpg-backup` in that app namespace for `15m` (`namespace-admin` for `grafana`, which is `sensitive`) and create a manual `Backup` CR with `spec.cluster.name: postgres`), Ceph (`HEALTH_OK`, 100% PGs `active+clean`), Cilium BGP (`3/3` established), and `vmi/devbox` `Running`.

______________________________________________________________________

### 2.6 Rollback (`Rollback`)

`Rollback` returns one node to the Talos version it ran before a `Succeeded` or `Failed` `UpgradeOS`. Kubernetes upgrades can't be rolled back.

Check eligibility before touching the node; jita refuses the rollback otherwise:

- The `UpgradeOS` was run by jita `v0.4.0` or later (older runs recorded no boot lineage), and it's the most recent `UpgradeOS` or `Rollback` dispatched to that node.
- The node is running that upgrade's target version (an upgrade that failed before booting the new version can't be rolled back).
- If the `UpgradeOS` still holds a fence, clear it first (section 2.7).

Then create the `TalosUpgrade` and request the grant below. The controller gathers read-only evidence (node identity, current version, peer health, and etcd quorum) while the request is pending; if `status.rollback` stays empty or the request is denied, stop and report to the user before draining anything. The rollback reboots the node without cordoning or draining, so do Steps 1 to 3 of section 2.3 after the evidence appears and before approval. If no rollback is dispatched, undo them with Step 5 of section 2.3.

- **Grant:** `talos-rollback`
- **Target:** `"${TU_NAME}@${TU_UID}"`
- **Duration:** `30m`
- **Reason:** `"Roll back NODE to <FROM_VERSION> after <UPGRADE_NAME>: <what went wrong>"`

```sh
REQ_UID=$(kubectl auth whoami -o jsonpath='{.status.userInfo.uid}')
TU_NAME="rollback-${NODE}-$(date -u +%Y%m%d-%H%M%S)"
kubectl create -f - <<EOF
apiVersion: jita.axolotl.cloud/v1alpha1
kind: TalosUpgrade
metadata:
  name: ${TU_NAME}
  namespace: jita
spec:
  requester:
    namespace: devbox
    name: devbox
  requesterUID: ${REQ_UID}
  operation: Rollback
  nodes:
  - ${NODE}
  rollback:
    targetUpgrade: ${UPGRADE_NAME}
    toVersion: ${FROM_VERSION}
EOF

TU_UID=$(kubectl -n jita get talosupgrade "$TU_NAME" -o jsonpath='{.metadata.uid}')
jita request talos-rollback "${TU_NAME}@${TU_UID}" 30m \
  "Roll back ${NODE} to ${FROM_VERSION} after ${UPGRADE_NAME}: <what went wrong>"
```

`FROM_VERSION` is the node's `fromVersion` in the `UpgradeOS` object's status. Wait for `status.phase == Succeeded`, release the request, then finish with Step 5 of section 2.3.

______________________________________________________________________

### 2.7 ClearFence (`ClearFence`)

Before sending a mutating RPC (or streaming `EtcdSnapshot`), `jita-talos-provider` attaches the `jita.axolotl.cloud/talos-upgrade-fence` finalizer and persists `status.nodes[].dispatchedAt`. If the operation fails, is canceled, expires, is revoked, or is deleted with an ambiguous or in-flight dispatch, the fence stays held and blocks all future non-`ClearFence` `TalosUpgrade` operations cluster-wide.

**Mandatory step before requesting `ClearFence`:** Inspect the cluster read-only first (`kubectl -n jita get talosupgrade <FENCED_UPGRADE> -o yaml`, `kubectl get nodes -o wide`, Ceph/CNPG status, and an `os:reader` check of the fenced node's Talos version, boot state, services, and `etcd` health). Report the findings to the user and include a factual summary in the request reason. Never request `ClearFence` blindly.

`ClearFence` takes no `spec.nodes` and never calls any mutating Talos RPC.

- **Grant:** `talos-clear-fence`
- **Target:** `"${TU_NAME}@${TU_UID}"`
- **Duration:** `15m`
- **Reason:** `"Clear dispatch fence on <FENCED_UPGRADE> after verifying <SUMMARY>"`

```sh
REQ_UID=$(kubectl auth whoami -o jsonpath='{.status.userInfo.uid}')
TU_NAME="clear-fence-$(date -u +%Y%m%d-%H%M%S)"
kubectl create -f - <<EOF
apiVersion: jita.axolotl.cloud/v1alpha1
kind: TalosUpgrade
metadata:
  name: ${TU_NAME}
  namespace: jita
spec:
  requester:
    namespace: devbox
    name: devbox
  requesterUID: ${REQ_UID}
  operation: ClearFence
  clearFence:
    targetUpgrade: ${FENCED_UPGRADE}
EOF

TU_UID=$(kubectl -n jita get talosupgrade "$TU_NAME" -o jsonpath='{.metadata.uid}')
jita request talos-clear-fence "${TU_NAME}@${TU_UID}" 15m \
  "Clear dispatch fence on ${FENCED_UPGRADE} after verifying ${SUMMARY}"
```

While the `AccessRequest` is `Pending`, `jita-talos-provider` populates `status.clearFence` with read-only per-node and cluster evidence (Talos version, pre/post boot ID, whether rebooted on the same node identity, service health, etcd membership/health, and Kubernetes node `Ready` status and kubelet version). `jita-web` blocks approval until `status.clearFence` is populated and binds it into `planDigest`.

Once approved and `TalosUpgrade.status.phase == Succeeded`, run `jita release <request-name>` and confirm `status.fenceCleared` is recorded on `${FENCED_UPGRADE}` and `jita.axolotl.cloud/talos-upgrade-fence` has been removed.

______________________________________________________________________

### 2.8 KubeVirt and CDI upgrades

KubeVirt and CDI are declared in `kubernetes/projects/core/kubevirt/kustomization.yaml` (currently KubeVirt `v1.8.4`) and `kubernetes/projects/core/cdi/kustomization.yaml` (currently CDI `v1.65.0`). Argo CD syncs changes on merge; no node reboot is needed. KubeVirt live-migrates running VMs during its workload update. Check the compatibility comments in both kustomizations when choosing versions.

1. Bump CDI first and let Argo CD sync it. After it is `Synced` and `Healthy`, check Prometheus targets for CDI: CDI `1.66+` requires a bearer token for `/metrics`, so the ServiceMonitor may stop scraping and need authentication.
2. Bump KubeVirt as a separate Argo CD sync. Do not skip KubeVirt minor versions; step one minor at a time (for example, `1.8` to `1.9`, then `1.9` to `1.10`). Before the `1.9` to `1.10` step, confirm `MigrationStallDetection` is not enabled:
   ```sh
   kubectl -n kubevirt get kubevirt kubevirt -o jsonpath='{.spec.configuration.developerConfiguration.featureGates}{"\n"}'
   ```
3. Let Argo CD apply server-side. Client-side `kubectl apply` fails on CRD annotation size.
4. Verify all VMs and VMIs are `Ready` and Argo CD is `Synced` and `Healthy`. `devbox` is live-migratable, and a migration that exceeds 10 minutes is a stop condition for the user (Section 3).

______________________________________________________________________

### 2.9 Break-glass (`talos-break-glass`)

Use break-glass only for an incident that the Tier 2 operations, `talos-cluster-reader`, and `node-maintainer` can't handle, such as a node that won't rejoin etcd. Never use it for routine work or to skip a step in this runbook. The one planned use is staging an `etcd` image pin (section 2.10), which no Tier 2 operation covers; the user authorizes each one.

- **Grant:** `talos-break-glass`, no target, at most `15m`. Ask for the shortest time that fits.
- **Reason:** the incident, the node, and the exact `talosctl` commands you plan to run.
- **Approval:** fresh Entra ID sign-in in jita-web only. Discord notifications, sent on a best-effort basis, mark every step with `BREAK-GLASS`.

```sh
jita run talos-break-glass 10m "<incident, node, and planned commands>" -- \
  sh -c 'talosctl --talosconfig "$JITA_CREDENTIAL_FILE" -n <NODE_IP> <command>'
```

The certificate carries `os:admin` and works on every node, whatever endpoint you pass, because `apid` forwards requests. Releasing the request deletes the delivered copy but doesn't revoke the certificate: it stays valid until the request's deadline, and open sessions keep working past it. Don't copy it, and don't read machine secrets or keys with it. Afterward, tell the user exactly what you ran and what changed.

______________________________________________________________________

### 2.10 etcd minor version upgrade

Talos runs the `etcd` image its own version defaults to unless `cluster.etcd.image` is set. Axolotl Cloud pins that image in `talos/controlplane-patch-x.yaml` and moves `etcd` in its own pass, one node at a time, apart from Talos OS and Kubernetes upgrades. The Talos default can be older than the release already running: Talos 1.11.6 defaults to `etcd` 3.6.5, which lacks fixes that 3.5.37 already had, so the move to 3.6 pinned 3.6.18. Read the `etcd` upgrade guide for the target minor version first; for 3.6, every 3.5 member must already run 3.5.32 or later.

#### How the change takes effect

`cluster.etcd.image` applies without a reboot (`--mode=no-reboot`): the saved config and `talosctl get etcdspec` change at once, but the running `etcd` keeps its old image. The new image starts only when the node reboots. Stage the pin on each node just before that node's reboot, never on all three up front, because an unplanned reboot of a staged node would start the new version out of order.

While versions are mixed, the cluster runs at the lowest version. For 3.5 to 3.6:

| After rebooting | `etcd_server_version` | `etcd_cluster_version == 1` | `STORAGE` in `etcd status` |
| --------------- | --------------------- | --------------------------- | -------------------------- |
| First node      | 3.6 on 1, 3.5 on 2    | `3.5` on all three          | `3.5.0` on all three       |
| Second node     | 3.6 on 2, 3.5 on 1    | `3.5` on all three          | `3.5.0` on all three       |
| Third node      | 3.6 on all three      | `3.6` within minutes        | `3.6.0` on all three       |

`STORAGE 3.6.0` on any member before the third reboot means storage schema detection failed (Talos reports the binary's `major.minor.0` when `etcd` reports nothing). Stop.

Until the third reboot, a member can go back to the old binary: re-pin the old image on it and reboot it the same way. The third reboot is the point of no return for old binaries: the cluster version moves up, and an old binary can no longer join. After it, the options in order are:

1. Fix forward on the new version, or move to another patch of it.
2. While the cluster is healthy, take a fresh snapshot, then use etcd's [official downgrade](https://etcd.io/docs/v3.6/downgrades/downgrade_3_6/), which Talos 1.11 exposes: `talosctl -n <leader IP> etcd downgrade validate 3.5`, then `talosctl -n <leader IP> etcd downgrade enable 3.5`. Wait until `etcd status` shows storage 3.5 on every member, then re-pin the old image and reboot one node at a time as above. `talosctl -n <leader IP> etcd downgrade cancel` reverts while any member still runs the new version; members already rebooted onto the old version then go back to the new image the same way. It needs a healthy cluster, so it can't rescue a failed member, and jita has no operation for it.
3. Restore a snapshot, as a maintainer, for disasters only. Talos disaster recovery resets `EPHEMERAL` on the control-plane nodes, which also destroys their Ceph mon stores, and it loses every Kubernetes write since the snapshot.

Get the user's explicit go before the third reboot.

#### Before the first node

1. Open a PR that changes `cluster.etcd.image` in `talos/controlplane-patch-x.yaml`, and merge it before staging any node. `talos/` changes don't deploy on merge, but once a member runs the new version, a config generated from Git must never put a member back on the old one.
2. Complete Section 1, and choose the node order as in section 2.4 (canary first; the `devbox` host and the `etcd` leader last).
3. Take a jita `EtcdSnapshot` from the leader (Section 2.2), and ask a maintainer for an off-cluster snapshot (`talosctl -n <leader IP> etcd snapshot <file>`). The jita copy is stored on Ceph in the same cluster.
4. Turn off the Ceph balancer and set `noout` (Section 2.3, Step 2). Keep both for the whole pass.
5. Download a `talosctl` that matches the nodes' Talos version. A newer client re-encodes the machine config, so its `patch --dry-run` can show changes that have nothing to do with the pin.
   ```sh
   TALOS_VERSION=v1.11.6
   URL="https://github.com/siderolabs/talos/releases/download/${TALOS_VERSION}"
   mkdir -p ~/bin
   curl -fsSLo ~/bin/talosctl-${TALOS_VERSION} "${URL}/talosctl-linux-amd64"
   curl -fsSL "${URL}/sha256sum.txt" | grep ' talosctl-linux-amd64$'
   sha256sum ~/bin/talosctl-${TALOS_VERSION}   # must match the line above
   chmod +x ~/bin/talosctl-${TALOS_VERSION}
   ```

#### Repeat for each node `NODE`

1. Stage the pin with `talos-break-glass`. The script pre-pulls the image, so the reboot doesn't depend on the registry, then applies the patch only if the dry run changes nothing but the image line and needs no reboot. It checks each `talosctl` exit status directly: with `pipefail`, a filter such as `talosctl image pull ... | grep -v WARNING` fails when `talosctl` succeeds silently.
   ```sh
   NODE=axolotl-1 NODE_IP=10.0.10.11
   ETCD_IMAGE=gcr.io/etcd-development/etcd:v3.6.18
   TALOSCTL=~/bin/talosctl-v1.11.6
   jita run talos-break-glass 10m \
     "Stage the etcd pin on ${NODE} (${NODE_IP}): image pull ${ETCD_IMAGE}, then patch machineconfig --mode=no-reboot (dry run first), changing only cluster.etcd.image" -- \
     bash -uo pipefail -c '
       ip=$1 img=$2 talosctl=$3
       tc() { "$talosctl" --talosconfig "$JITA_CREDENTIAL_FILE" -e "$ip" -n "$ip" "$@"; }
       patch=$(mktemp)
       cleanup() { rm -f "$patch"; }
       trap cleanup EXIT
       printf "cluster:\n  etcd:\n    image: %s\n" "$img" > "$patch"
       tc image pull --namespace system "$img" || { echo "image pull failed"; exit 1; }
       tc image list --namespace system | grep etcd
       out=$(tc patch machineconfig --patch @"$patch" --mode=no-reboot --dry-run 2>&1) || { echo "$out"; echo "dry run failed"; exit 1; }
       echo "$out"
       other=$(echo "$out" | grep -E "^[+-]" | grep -vE "^(\+\+\+|---)" | grep -vE "^[+-][[:space:]]+image: gcr\.io/etcd-development/etcd:")
       if [ -n "$other" ] || ! echo "$out" | grep -q "without a reboot" || ! echo "$out" | grep "^+" | grep -qF "image: $img"; then
         echo "dry run changes more than the etcd image or needs a reboot; not applying"; exit 1
       fi
       tc patch machineconfig --patch @"$patch" --mode=no-reboot || { echo "patch failed"; exit 1; }
       tc get etcdspec -o jsonpath="{.spec.image}"
       tc etcd status
     ' _ "$NODE_IP" "$ETCD_IMAGE" "$TALOSCTL"
   ```
   `etcdspec` must show the new image while `etcd status` still shows the old `PROTOCOL` on `NODE`. If `NODE` is the `etcd` leader, add `tc etcd forfeit-leadership` at the end of the script (and to the reason), or ask a maintainer to run it.
2. Migrate `devbox` if it's on `NODE`, then cordon and drain (Section 2.3, Steps 1 and 3).
3. Create the `Reboot` `TalosUpgrade` and request `talos-reboot` (Section 2.3, Step 4, `mode: default`). Before the user approves it, check with `talos-cluster-reader` that `etcd status` shows three healthy voters agreeing on a leader other than `NODE`, and no alarms. Before the second reboot, another member must still run the old version. Before the third, `NODE` must be the only member on the old version and `etcd_cluster_version` must still report the old minor.
4. Verify `etcd` after the reboot. In Prometheus, the old `etcd_server_version` series for `NODE` lingers for a few minutes after the restart. Leader changes should stop once `NODE` is back; repeated elections are a stop.
   ```sh
   prom() {
     kubectl get --raw "/api/v1/namespaces/monitoring/services/http:prometheus-k8s:web/proxy/api/v1/query?query=$(jq -rn --arg q "$1" '$q|@uri')" |
       jq -r '.data.result[] | [.metric.instance, .metric.server_version // .metric.cluster_version // "", .value[1]] | @tsv'
   }
   prom 'etcd_server_version'
   prom 'etcd_cluster_version == 1'
   prom 'etcd_server_is_leader == 1'
   prom 'up{job="etcd"}'
   prom 'increase(etcd_server_leader_changes_seen_total[15m])'

   jita run --allow-credential-env=TALOSCONFIG talos-cluster-reader 15m "Verify etcd on ${NODE} after its reboot" -- \
     bash -euo pipefail -c '
       talosctl -n "$1" logs etcd | grep "\"starting an etcd server\"" | tail -n 1 | grep -o "\"etcd-version\":\"[^\"]*\""
       talosctl -n "$1" logs etcd | grep "initial corruption checking passed" | tail -n 1
       talosctl -n "$1" logs etcd | grep -E "Failed to detect storage schema|cannot downgrade|\"level\":\"(panic|fatal)\"" || echo "no fatal etcd log lines"
       talosctl -n 10.0.10.10,10.0.10.11,10.0.10.12 etcd status
       talosctl -n 10.0.10.10 etcd members
       talosctl -n 10.0.10.10,10.0.10.11,10.0.10.12 etcd alarm list
     ' _ "$NODE_IP"
   ```
   Require the new version in the log banner and in `PROTOCOL` for `NODE`, the versions in the table above, the same three member IDs as voters, and no alarms.
5. Uncordon `NODE` and complete the Section 3 gates with `noout` still set. Wait for the `EtcdMemberDown` alert from the reboot to resolve.

#### After the last node

1. Confirm `PROTOCOL` and `STORAGE` show the new version on all three members (`3.6.18` and `3.6.0` for the move to 3.6), and that `etcd_cluster_version == 1` reports the new minor version on all three.
2. Unset `noout` and turn the balancer back on (Section 2.3, Step 5).
3. Take a jita `EtcdSnapshot` and ask a maintainer for an off-cluster snapshot.
4. Update the baseline at the top of this runbook.

Right after a control-plane node reboots, a `jita request` can fail admission with `failed to find resource referenced by paramKind` for `AccessCatalog` while the API server starts. Retry after a minute.

______________________________________________________________________

### 2.11 Argo CD app stuck on its own CRDs

Argo CD dry-runs every existing object of an app against the cluster's CRDs before it syncs. If one change bumps an app's CRDs and also sets a new field in a custom resource of the same app, the dry-run fails, the app shows a `ComparisonError` such as `.spec.serviceDiscoveryRole: field not declared in schema`, and Argo CD refuses every sync, manual or selective. The `kubernetes-crds` hook catches this before merge for CRDs in the repo. If it gets through, either revert the custom resource change in a pull request, or apply the app's CRDs by hand as below. Sync waves, `SkipDryRunOnMissingResource`, and turning off server-side diff don't help.

1. Confirm the error:
   ```sh
   APP=monitoring
   kubectl -n argocd get applications.argoproj.io "${APP}" \
     -o jsonpath='{range .status.conditions[*]}{.type}: {.message}{"\n"}{end}'
   ```
2. From a worktree at `origin/main`, render the app's CRDs and split them by sync option. Argo CD replaces CRDs marked `Replace=true` instead of applying them, so do the same:
   ```sh
   DIR=kubernetes/projects/core/${APP}
   OUT=$(mktemp -d)
   .github/scripts/check-tools.sh kustomize build --enable-helm --load-restrictor LoadRestrictionsNone "${DIR}" |
     .github/scripts/check-tools.sh yq 'select(.kind == "CustomResourceDefinition")' >"${OUT}/crds.yaml"
   .github/scripts/check-tools.sh yq 'select(.metadata.annotations["argocd.argoproj.io/sync-options"] // "" | test("Replace=true"))' \
     "${OUT}/crds.yaml" >"${OUT}/replace.yaml"
   .github/scripts/check-tools.sh yq 'select(.metadata.annotations["argocd.argoproj.io/sync-options"] // "" | test("Replace=true") | not)' \
     "${OUT}/crds.yaml" >"${OUT}/apply.yaml"
   ```
3. Apply them under `cluster-admin`. `kubectl replace` fails on a CRD that doesn't exist yet; remove those from `replace.yaml`, since Argo CD creates new CRDs on its own. The server-side apply uses Argo CD's field manager, so Argo CD keeps owning the fields:
   - **Grant:** `cluster-admin`, no target
   - **Duration:** `15m`
   - **Reason:** `"Apply <APP> CRDs from main so Argo CD can compare the app (<field> not declared in schema)"`
   ```sh
   jita run cluster-admin 15m "Apply ${APP} CRDs from main so Argo CD can compare the app (<field> not declared in schema)" -- \
     bash -euo pipefail -c '
       if [ -s "$1/replace.yaml" ]; then kubectl replace -f "$1/replace.yaml"; fi
       if [ -s "$1/apply.yaml" ]; then
         kubectl apply --server-side --force-conflicts --field-manager=argocd-controller -f "$1/apply.yaml"
       fi
     ' _ "${OUT}"
   ```
4. Hard-refresh the app with `devbox`'s standing access, then check that it compares and syncs:
   ```sh
   kubectl -n argocd annotate applications.argoproj.io "${APP}" argocd.argoproj.io/refresh=hard --overwrite
   kubectl -n argocd get applications.argoproj.io "${APP}"
   ```
5. If the same error stays after the CRDs are updated, the application controller may hold a stale schema (argoproj/argo-cd#31180). Restart it with `namespace-admin` in `argocd`:
   ```sh
   jita run namespace-admin argocd 15m "Restart the Argo CD application controller to reload ${APP}'s CRD schemas" -- \
     kubectl -n argocd rollout restart statefulset/argocd-application-controller
   ```

______________________________________________________________________

## 3. Between-node checks and stop conditions

### Between-node verification gates

Every gate below must pass after uncordoning a node before starting the next node.

1. **Node and API health:** `kubectl get nodes -o wide` shows all three nodes `Ready` and schedulable with the expected `OS-IMAGE` and Kubernetes `VERSION`; `/readyz?verbose` passes; `kubectl get csr` has `0` `Pending`; `kubectl logs` succeeds on a pod running on the rebooted node.
2. **Talos and `etcd` (`os:reader`):** `talosctl version` matches expected versions, `talosctl services` is healthy on all three nodes, `talosctl etcd status` and `etcd members` show `3/3` healthy voting members with one agreed leader, and `etcd alarm list` is empty.
3. **Ambient mesh enrollment:**
   - `kubectl -n istio-system logs <istio-cni-node-on-rebooted-node>` has zero pods with `does not appear to have any assigned IPs` and no later `name=<pod>` enrollment line.
   - `kubectl -n istio-system logs <ztunnel> --since=3m` across all three nodes has zero `:15008` `Connection refused` errors to live pod IPs. Right after a reboot, expect a burst of refusals while the `argocd-redis-ha-server` pods start; it stops within a minute. Refusals that continue past that are the black-hole case below.
   - If any pods are black-holed, delete them in this order (never remove any namespace from the ambient mesh): OSDs (wait for `9` up) -> active `rook-ceph-mgr` -> `rook-ceph-mon` pods one at a time (wait for quorum `a,b,c` between each) -> RGWs -> remaining pods -> `ceph mgr fail`. Use `namespace-admin` for `sensitive` namespaces (`rook-ceph`, `loki`, `grafana`, and `argocd`, e.g., `argocd-redis-ha-server-*`) and `pod-operator` for app namespaces.
4. **CSI and Loki knock-on checks:**
   - Zero pods stuck in `ContainerCreating` with `an operation with the given Volume ID ... already exists`. If seen, delete that node's CephFS node plugin pod (`kubectl -n rook-ceph get pods -l app=rook-ceph.cephfs.csi.ceph.com-nodeplugin --field-selector spec.nodeName=<node>`) with `namespace-admin` in `rook-ceph` (kernel mounts survive), then delete the stuck pod.
   - `loki-backend` (`3/3`) and `loki-read` (`3/3`) are `Ready` with no `empty ring` errors. (If seen, delete `loki-backend` once RGW is healthy, then delete `loki-read` with `namespace-admin` in `loki`.)
5. **Cilium BGP:** `kubectl get ciliumbgpnodeconfigs` shows `peeringState: established` and `4` advertised routes on all three nodes; Prometheus `cilium_bgp_control_plane_session_state == 1` across three series.
6. **Workloads and hard anti-affinity convergence:** Zero `Pending` pods cluster-wide. All three-replica hard anti-affinity workloads (`argocd-redis-ha-server`, `argocd-redis-ha-haproxy`, `loki-backend`, `loki-write`, `loki-read`, `rook-ceph-rgw-axolotl-object-store-a`, `rook-ceph-rgw-axolotl-private-object-store-a`, and `coredns-internal`) are back to `3/3` `Ready`. Core control planes (`istiod`, `axolotl`, `axolotl-internal`, `kyverno-admission-controller`, `jita-controller`, `jita-web`) and single-replica `jita-talos-provider` are all `Ready`.
7. **CNPG and Argo CD:** All six CNPG clusters show `1/1`, `Cluster in healthy state`, and `ContinuousArchiving=True`. All Argo CD `applications.argoproj.io` are `Synced` and `Healthy`.
8. **Ceph full recovery:**
   - `ceph status` and Prometheus show `HEALTH_OK` (`ceph_health_status == 0`), or `HEALTH_WARN` for the `noout` flag alone while a rolling pass keeps it set, `9/9` OSDs up and in, `3/3` mons in quorum, and **100% of PGs `active+clean`** (`sum(ceph_pg_total - ceph_pg_clean) == 0`, `sum(ceph_pg_total - ceph_pg_active) == 0`).
   - `kubectl -n rook-ceph get pdb` shows **zero `rook-ceph-osd-host-*` PDBs**. `HEALTH_OK` alone is not enough to proceed.
   - If RGW pods restarted on the rebooted node, check active `rook-ceph-mgr` logs for `RGW REST API cannot be reached`; run `ceph mgr fail` in `rook-ceph-tools` and verify in-mesh HTTP `200` to RGW pod IPs on `:8080` and `https://s3.axolotl.cloud` from `rook-ceph-tools`.
9. **`devbox` VM health (if migrated):** `vmi/devbox` is `Running`, `Ready=True`, `LiveMigratable=True`, `AgentConnected=True`, on its new node.

### Stop conditions

Halt immediately, release any unnecessary grants (never releasing a `Running` Tier 2 grant unless aborting deliberately), and ask the user if any of the following occurs:

01. **Node fails to return `Ready` within 10 minutes** of a reboot or upgrade (requires NanoKVM console inspection on VLAN 199, unreachable from `devbox`).
02. **`etcd` quorum or API server instability:** Fewer than three healthy voting `etcd` members after recovery, no leader, leader/member disagreement across nodes, more than one node `NotReady`, or `/readyz?verbose` fails.
03. **Any held dispatch fence:** A `TalosUpgrade` ends in `Failed`, `Cancelled`, or expired/revoked state while holding `jita.axolotl.cloud/talos-upgrade-fence`. Inspect read-only state and report to the user before requesting `ClearFence`.
04. **Ceph fails to recover:** Fewer than three mons in quorum, fewer than nine OSDs up after node return and ambient-mesh check, any PG stuck `inactive`, `unknown`, or `down` for more than 5 minutes after OSDs are up, or a `rook-ceph-osd-host-*` PDB persists for more than 15 minutes after uncordon.
05. **`devbox` live migration fails or stalls for more than 10 minutes:** Do not cordon or reboot `devbox`'s host node.
06. **Fail-closed admission webhook outage:** `istiod`, `kyverno-admission-controller`, `virt-api`, `cnpg`, `cert-manager`, `external-secrets`, `crossplane`, or `cdi` fails to recover within 3 minutes and blocks pod or object operations.
07. **Mesh black-hole on approval path or repeated core black-holes:** `jita-web` or `axolotl-internal` is black-holed, `jita.axolotl.cloud` is unreachable, or two consecutive core daemons are black-holed after reboot.
08. **Kubelet serving certificate failure:** `Pending` CSRs accumulate or `kubectl logs`/`exec` fails with TLS errors on the rebooted node.
09. **Unexpected OOM kills, core crashloops, or stuck `Pending` pods:** Any unexpected node OOM kill, core daemon in `CrashLoopBackOff`, or `Pending` pod remaining more than 5 minutes after uncordon.
10. **Unexpected `UpgradeK8s` dry-run plan or preflight failure:** The dry run plans versions other than the target, misses a node, or fails a `SelfSubjectAccessReview` check, or a `kube-proxy` DaemonSet exists.

______________________________________________________________________

## 4. Staged first-run tests

Run these tests **in order** with a maintainer reachable at a workstation for out-of-band recovery. Complete Section 1 preflight checks before Stage 1, and do not advance to the next stage until every success criterion of the current stage passes.

Stages 1 to 4 have passed: the Talos `v1.11.6` pass ran `os:reader`, `EtcdSnapshot`, and `UpgradeOS` on all three nodes, and the `etcd` 3.6 pass ran `Reboot` on all three. Stage 5 hasn't run yet.

For Stages 3 and 4, pick one node that is **not** hosting `vmi/devbox` (check `kubectl -n devbox get vmi devbox -o jsonpath='{.status.nodeName}'`, e.g., `axolotl-2`).

### Stage 1: `os:reader` diagnostics (Tier 1 certificate delivery)

- **Objective:** Verify `jita-talos-provider` mints valid Ed25519 `os:reader` certificates signed by `jita-system/jita-talos-ca`, `devbox` can reach `10.0.10.10–12:50000`, server TLS verification succeeds, `jita run` cleans up credentials, and Talos RBAC enforces read-only scope on all three nodes.
- **Procedure:**
  1. Run the Section 2.1 `os:reader` check (`talosctl version`, `services`, `etcd status`, `etcd members`, `etcd alarm list`) against `10.0.10.10,10.0.10.11,10.0.10.12` using `jita run --allow-credential-env=TALOSCONFIG`.
  2. Within the same or a second short `os:reader` run, execute one negative authorization check (`talosctl -n 10.0.10.10,10.0.10.11,10.0.10.12 get machineconfigs`) to confirm `os:admin`-only resources are rejected on every node.
- **Success criteria:**
  - All read-only commands succeed across `axolotl-0`, `axolotl-1`, and `axolotl-2` with no TLS verification errors.
  - `get machineconfigs` fails with `PermissionDenied` on all three nodes (confirming `machine.features.rbac: true`).
  - The `AccessRequest` ends in `Released`, the temporary `talosconfig` file is deleted, and no delivery `Secret`, `Role`, or `RoleBinding` remains in namespace `devbox`.

### Stage 2: `EtcdSnapshot` (Tier 2 controller, non-disruptive)

- **Objective:** Verify Tier 2 `TalosUpgrade` admission (`jita-talosupgrade` VAP), `<name>@<uid>` target binding, `jita-web` `planDigest` approval, in-cluster `os:etcd:backup` execution, snapshot persistence to `/var/lib/jita-talos-provider/etcd-snapshots`, and automatic fence release without restarting any node.
- **Procedure:** Follow Section 2.2 targeting `axolotl-0` (or any single control-plane node).
- **Success criteria:**
  - `TalosUpgrade` reaches `status.phase: Succeeded`.
  - `status.etcdSnapshot` records `node`, `sizeBytes > 0`, a 64-character hex `sha256`, and a basename `fileName` (no raw bytes or full filesystem path).
  - `jita.axolotl.cloud/talos-upgrade-fence` finalizer is removed and the `AccessRequest` ends in `Released`.
  - A maintainer confirms the `0600` snapshot file exists on the `jita-talos-etcd-snapshots` PVC and matches `status.etcdSnapshot.sha256`.
  - Zero cluster disruption (`etcd`, Ceph, CNPG, and Argo CD remain healthy).

### Stage 3: Single-node reboot (`Reboot`)

- **Objective:** Verify the full maintenance sequence on one non-`devbox` node: Ceph prep, `node-maintainer` cordon/drain (which evicts any CNPG primaries), Tier 2 `Reboot`, boot-ID rotation proof on the same node identity, uncordon, ambient mesh verification, and Ceph recovery.
- **Procedure:** Follow Section 2.3 on the chosen non-`devbox` node with `mode: default` (or `mode: powercycle` to exercise full UEFI/POST reset and `allowPowercycle: true`).
- **Success criteria:**
  - Any CNPG `postgres-1` pods on the target node were evicted by the drain and came back healthy on another node, and `kubectl drain` succeeded without `--disable-eviction`.
  - `TalosUpgrade` reaches `status.phase: Succeeded` with a changed boot ID on the same `nodeIdentity` and its fence finalizer removed; `AccessRequest` ends in `Released`.
  - The node returns `Ready` within 10 minutes.
  - All Section 3 between-node gates pass: `etcd` 3/3 healthy, 0 unenrolled ambient pods in `istio-cni-node`, 0 `:15008` refusals in `ztunnel`, BGP `3/3` established with 4 advertised routes, 0 `Pending` pods, all 6 CNPG clusters healthy + `ContinuousArchiving=True`, all Argo CD apps `Synced`/`Healthy`, Ceph `HEALTH_OK` with 100% PGs `active+clean`, 0 `rook-ceph-osd-host-*` PDBs, `noout` unset, and `balancer on`.

### Stage 4: Single-node Talos OS upgrade (`UpgradeOS`)

- **Objective:** Verify `UpgradeOS` schematic allowlist enforcement, version-step checks, `Preserve: true`, Secure Boot UKI installation with previous UKI retention, unattended TPM2 LUKS2 unlock on the new version, and full node recovery.
- **Procedure:**
  1. Confirm the target Talos release tag above the current version (`<FROM_VERSION>`) with the user (at most one minor version step, using the pinned Secure Boot schematic).
  2. Follow Section 2.4 for **one** non-`devbox` node only (use the Stage 2 snapshot if still fresh, otherwise take a new `EtcdSnapshot`). Record the `UpgradeOS` `TalosUpgrade` name (`${STAGE4_UPGRADE}`) under `/home`.
- **Success criteria:**
  - `TalosUpgrade` reaches `status.phase: Succeeded` with `status.nodes[0].fromVersion == <FROM_VERSION>`, `status.nodes[0].toVersion == <TARGET_TAG>`, a new boot ID on the same `nodeIdentity`, and the fence finalizer removed; `AccessRequest` ends in `Released`.
  - `kubectl get nodes -o wide` and `os:reader` `talosctl version` confirm the target node is running `<TARGET_TAG>`.
  - The node unlocked its TPM2-encrypted disks and booted cleanly without console intervention.
  - All Section 3 between-node gates pass (including Ceph `HEALTH_OK`, 100% PGs `active+clean`, 0 `rook-ceph-osd-host-*` PDBs, `noout` unset, and `balancer on`).

### Stage 5: Rollback (`Rollback`)

- **Objective:** Verify boot lineage, pre-approval evidence, the Secure Boot rollback to the previous UKI, unattended TPM2 unlock on the previous version, and recovery.
- **Procedure:** Follow section 2.6 on the Stage 4 node, targeting `${STAGE4_UPGRADE}`. Stage 4 must have run on jita `v0.4.0` or later.
- **Success criteria:**
  - `status.rollback` shows the node's identity, `<TARGET_TAG> -> <FROM_VERSION>`, healthy peers, and etcd quorum before approval.
  - The `TalosUpgrade` reaches `Succeeded` with a new boot ID on the same `nodeIdentity`, the node runs `<FROM_VERSION>`, and the fence finalizer is removed.
  - The node unlocked its disks without console intervention, and all section 3 gates pass.

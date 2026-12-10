---
icon: lucide/key-round
---

# Just-in-time Access

Agents on the devbox share one Kubernetes identity, the `devbox` service account in the `devbox` namespace. It has read-only access and can't read secrets. When an agent needs more, a maintainer grants it a role from a fixed catalog for a limited time with jita (just-in-time access). Every grant is a `RoleBinding`, or a `ClusterRoleBinding` for `cluster-admin`, that [Kyverno's cleanup controller](https://kyverno.io/docs/policy-types/cleanup-policy/#cleanup-label) deletes when its `cleanup.kyverno.io/ttl` label expires.

jita is rolled out in phases. In phase 1, a maintainer runs the `grant` script from their workstation with an admin kubeconfig context, and no jita code runs in the cluster. The `jita` Argo CD app holds the catalog's custom roles and lets the cleanup controller delete role bindings.

## Roles

| Role | Bound ClusterRole | Scope | Default | Maximum |
| --- | --- | --- | --- | --- |
| `secrets-reader` | `jita-secrets-reader`: get and list secrets | Namespace | 30m | 2h |
| `pod-operator` | `jita-pod-operator`: delete pods, and patch and scale deployments, statefulsets, daemonsets, and replicasets | Namespace | 30m | 4h |
| `pod-exec` | `jita-pod-exec`: exec, attach, and port-forward to pods | Namespace | 30m | 2h |
| `namespace-admin` | The built-in `admin` role | Namespace | 1h | 4h |
| `cluster-admin` | The built-in `cluster-admin` role | Cluster | 15m | 1h |

No role can be granted in the `jita`, `kyverno`, or `kube-system` namespaces.

Each binding is named `jita-<role>-<id>` and has these labels and annotation:

- `app.kubernetes.io/managed-by: jita`
- `jita.axolotl.cloud/role: <role>`
- `cleanup.kyverno.io/ttl: <duration>`, counted from when the binding was created
- `jita.axolotl.cloud/reason: <reason>`, as an annotation

The cleanup controller checks its permissions every minute, so it starts watching bindings within a minute of the `jita` app syncing, without a restart. It deletes a binding shortly after the TTL expires.

## Asking for Access

An agent asks the user for a grant and states:

- The role, from the catalog above
- The namespace, except for `cluster-admin`
- The duration, up to the role's maximum
- The reason

When the agent is done, it tells the user so the grant can be revoked before it expires.

## Granting Access

The `grant` script is in `scripts/` in the infrastructure repository. It uses the current kubeconfig context, and it refuses roles outside the catalog, durations over a role's maximum, and the forbidden namespaces.

```sh
# Grant a role in a namespace. The duration is optional and defaults to the role's default.
scripts/grant pod-exec jellyfin 45m "check sonarr's config files"

# Grant cluster-admin. It takes no namespace.
scripts/grant cluster-admin 15m "debug a stuck CSI volume attachment"

# Print the binding without creating it.
scripts/grant --dry-run secrets-reader whoami "test"

# List active grants with their remaining time.
scripts/grant ls

# Revoke a grant early.
scripts/grant revoke jita-pod-exec-1a2b3c
```

---
icon: lucide/git-pull-request-arrow
---

# GitOps

GitOps is the practice of using Git as the single source of truth for declarative infrastructure. We use [Argo CD](https://argoproj.github.io/cd/) to continuously reconcile the cluster to match the desired state in our [infrastructure repository](https://github.com/axolotlcloud/infrastructure). If the current state of the cluster drifts from the desired state declared in Git, Argo CD automatically synchronizes the cluster. This also means that every change to the cluster is a commit, which gives us auditable history and easier rollbacks.

## Argo CD

We run the high availability install of Argo CD and bootstrap it with a single [`ApplicationSet`](https://argo-cd.readthedocs.io/en/stable/operator-manual/applicationset/). Applications live in `kubernetes/projects/{core,apps}/<app>`. The `ApplicationSet` at `kubernetes/projects/root/bootstrap/applicationset.yaml` scans the project directories in our repository and creates an Argo CD application for each directory it finds, with automatic synchronization enabled. To deploy something new to the cluster, we commit a new directory.

To render an app locally, run:

```sh
kustomize build --enable-helm --load-restrictor LoadRestrictionsNone kubernetes/projects/<project>/<app>
```

The repository checks are defined in `prek.toml`. Run `prek install` once per clone to run them on staged files at commit time, or `prek run --all-files` to check everything.

Here is an example of a simple application deployed with Argo CD:

![Argo CD application](../assets/argo-cd-dennispham-me.png)

## Manifests

All of our manifests are composed with [Kustomize](https://kustomize.io/). Any upstream Helm charts are rendered inline with Kustomize, so chart versions and values are stored in Git along with the rest of our resources. We also built a custom Kustomize generator that is a containerized [KRM function](https://kubectl.docs.kubernetes.io/guides/extending_kustomize/containerized_krm_functions/) which renders [Jsonnet](https://jsonnet.org/) configuration. Our monitoring app consumes the committed `kubernetes/projects/core/monitoring/kube-prometheus/build.yaml`, which the generator rebuilds out of band from the Jsonnet in `kube-prometheus/jsonnet/`. The Prometheus Operator CRDs are left out of that build and deployed by a separate `monitoring-crds` app[^1].

## Secrets

We encrypt secrets with [Sealed Secrets](https://github.com/bitnami-labs/sealed-secrets) so that they can be safely committed to a public repository. A `SealedSecret` can only be decrypted by the controller running in our cluster. For secrets that are built from values already present in the cluster, we use [External Secrets](https://external-secrets.io/) to compose them declaratively. We also manage some resources outside of the cluster with [Crossplane](https://www.crossplane.io/), such as the Microsoft Entra ID app registrations for SSO with OAuth2/OIDC.

## Automated Image Updates

[Argo CD Image Updater](https://argocd-image-updater.readthedocs.io/) is configured for Yonder: it watches the Yonder images in the container registry for new digests and commits updates back to the repository. All other images are pinned by hand.

[^1]: Learn more about our monitoring setup on the [observability page](./observability.md).

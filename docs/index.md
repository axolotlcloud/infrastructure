---
icon: lucide/house
---

# Axolotl Cloud

Welcome to the documentation for Axolotl Cloud infrastructure! We primarily operate a hyperconverged, highly available Kubernetes cluster on our hardware.

!!! info

    This documentation is currently a WIP and more content is coming soon!

The network access column shows where each service can be reached from: the internet, our network and VPN, or both. Many services also require single sign-on (SSO) via Microsoft Entra ID with an Axolotl Cloud account.

## Services

| Service       | URL                           | Description                           | Network Access      |
| ------------- | ----------------------------- | ------------------------------------- | ------------------- |
| Audrey Asked  | https://audreyasked.com       | A website to create polls!            | Public              |
| Axolotl Cloud | https://axolotl.cloud         | The landing page for Axolotl Cloud    | Public              |
| Dennis' Blog  | https://dennispham.me         | Tech, guitar, photography, and life   | Public              |
| Hubble        | https://hubble.axolotl.cloud  | Network flow observability            | Public              |
| Yonder        | https://yonder.sh             | A group trip planner                  | Public              |
| Immich        | https://photos.axolotl.cloud  | Photo and video storage               | Public and internal |
| Jellyfin      | https://watch.axolotl.cloud   | Media streaming and management        | Public and internal |
| OpenCloud     | https://office.axolotl.cloud  | File sharing & collaboration platform | Public and internal |
| S3            | https://s3.axolotl.cloud      | S3-compatible object storage          | Public and internal |
| Sure          | https://finance.axolotl.cloud | Personal finance platform             | Public and internal |
| WhoAmI        | https://whoami.axolotl.cloud  | HTTP debugging service                | Public and internal |
| Argo CD       | https://argocd.axolotl.cloud  | GitOps continuous delivery            | Internal            |
| Ceph          | https://ceph.axolotl.cloud    | Ceph storage dashboard                | Internal            |
| Grafana       | https://grafana.axolotl.cloud | Metrics and log dashboards            | Internal            |
| Kiali         | https://kiali.axolotl.cloud   | Service mesh observability            | Internal            |

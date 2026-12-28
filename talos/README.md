# Talos

To generate configuration for each node, run the following commands. Before applying, check each file with `talosctl -n <node-ip> apply-config --file <file> --dry-run`, using 10.0.10.10 for axolotl-0, 10.0.10.11 for axolotl-1, and 10.0.10.12 for axolotl-2. The generated files contain plaintext secrets and should be deleted after applying.

The node patches set the hostname in a `HostnameConfig` document, which needs Talos v1.12 or later.

```sh
talosctl gen config axolotl https://k8s.lan.axolotl.cloud:6443 --talos-version=v1.12.12 --kubernetes-version=1.34.13 --with-secrets secrets.yaml --config-patch @controlplane-patch-x.yaml --config-patch @controlplane-patch-0.yaml --output-types controlplane -o axolotl-0.yaml

talosctl gen config axolotl https://k8s.lan.axolotl.cloud:6443 --talos-version=v1.12.12 --kubernetes-version=1.34.13 --with-secrets secrets.yaml --config-patch @controlplane-patch-x.yaml --config-patch @controlplane-patch-1.yaml --output-types controlplane -o axolotl-1.yaml

talosctl gen config axolotl https://k8s.lan.axolotl.cloud:6443 --talos-version=v1.12.12 --kubernetes-version=1.34.13 --with-secrets secrets.yaml --config-patch @controlplane-patch-x.yaml --config-patch @controlplane-patch-2.yaml --output-types controlplane -o axolotl-2.yaml
```

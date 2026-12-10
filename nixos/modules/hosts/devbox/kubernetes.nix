# Read-only cluster access with the devbox ServiceAccount. Its token Secret is
# attached to the VM as a disk (serial "k8s"); the RBAC is in
# kubernetes/projects/apps/devbox/rbac.yaml.
let
  dir = "/var/lib/devbox-k8s";
in
{
  den.aspects.devbox.nixos =
    { pkgs, ... }:
    {
      fileSystems.${dir} = {
        device = "/dev/disk/by-id/virtio-k8s";
        fsType = "iso9660";
        options = [
          "ro"
          "nofail"
        ];
      };

      environment.etc."kubernetes/devbox.kubeconfig".text = ''
        apiVersion: v1
        kind: Config
        clusters:
        - name: axolotl
          cluster:
            server: https://kubernetes.default.svc.cluster.local
            certificate-authority: ${dir}/ca.crt
        users:
        - name: devbox
          user:
            tokenFile: ${dir}/token
        contexts:
        - name: axolotl
          context:
            cluster: axolotl
            user: devbox
        current-context: axolotl
      '';
      environment.variables.KUBECONFIG = "/etc/kubernetes/devbox.kubeconfig";

      environment.systemPackages = with pkgs; [
        k9s
        kubectl
        kubeseal
        talosctl
      ];
    };
}

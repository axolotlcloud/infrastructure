# Installs the devbox: builds its disk image and uploads it into the VM's root
# DataVolume (devbox-root, which waits for exactly that), through CDI's upload
# proxy. Needed once, or after the root disk is recreated; comin deploys
# everything after that.
#
#   nix run ./nixos#devbox-install
#
# Uses the current kubectl context; needs create on the DataVolume's upload
# subresource (cluster-admin does).
{ config, ... }:
{
  den.aspects.devbox.packages =
    { pkgs, ... }:
    {
      devbox-install =
        let
          image = config.flake.nixosConfigurations.devbox.config.system.build.kubevirtImage;
        in
        pkgs.writeShellApplication {
          name = "devbox-install";
          runtimeInputs = [
            pkgs.kubectl
            pkgs.kubevirt # virtctl
          ];
          text = ''
            images=(${image}/*.qcow2)
            port=18443
            kubectl port-forward -n cdi svc/cdi-uploadproxy "$port:443" >/dev/null &
            forward=$!
            trap 'kill "$forward"' EXIT
            sleep 3

            # CDI converts the qcow2 to raw on the way in.
            virtctl image-upload dv devbox-root \
              --namespace devbox \
              --no-create \
              --image-path "''${images[0]}" \
              --uploadproxy-url "https://127.0.0.1:$port" \
              --insecure
          '';
        };
    };
}

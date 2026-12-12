# The devbox as a KubeVirt guest: image format, network, disks and memory.
# The VM itself is kubernetes/projects/apps/devbox/virtualmachine.yaml.
{
  den.aspects.devbox.nixos =
    {
      config,
      lib,
      modulesPath,
      ...
    }:
    {
      # qcow2 image, GRUB on /dev/vda, virtio, qemu guest agent, serial console.
      imports = [ "${modulesPath}/virtualisation/kubevirt.nix" ];

      time.timeZone = "America/New_York";

      # Everything comes from this flake; without a cloud-init data source it
      # only slows down boot.
      services.cloud-init.enable = lib.mkForce false;

      # Cilium's tunnel routes use an MTU of 1450, but KubeVirt hands the guest
      # 1500 over DHCP (cilium/cilium#38828), so pin it.
      networking.useDHCP = false;
      networking.useNetworkd = true;
      systemd.network.networks."10-pod" = {
        matchConfig.Type = "ether";
        networkConfig.DHCP = "ipv4";
        dhcpV4Config = {
          UseMTU = false;
          UseDNS = false;
        };
        linkConfig.MTUBytes = "1450";
      };

      # DNS as a pod in the devbox namespace sees it, so `<svc>.<namespace>`
      # resolves here too. Not systemd-resolved, which applies search domains
      # only to single-label names.
      services.resolved.enable = false;
      networking.nameservers = [ "10.96.0.10" ]; # kube-dns
      networking.search = [
        "devbox.svc.cluster.local"
        "svc.cluster.local"
        "cluster.local"
      ];
      networking.resolvconf.extraOptions = [ "ndots:5" ];

      # Root is the uploaded image, grown to the volume size at boot. /home is
      # its own volume so root can be rebuilt without touching it.
      fileSystems."/home" = {
        device = "/dev/disk/by-id/virtio-home";
        fsType = "ext4";
        # Formatted on first boot, grown when the PVC is expanded.
        autoFormat = true;
        autoResize = true;
      };
      # NixOS creates home directories during activation, before this volume
      # is mounted over /home, so create them again on the volume itself.
      systemd.tmpfiles.rules = lib.mapAttrsToList (
        name: user: "d ${user.home} ${user.homeMode} ${name} ${user.group} -"
      ) (lib.filterAttrs (_: user: user.isNormalUser) config.users.users);
      # growpart makes its temporary directory in /tmp, which tmp.mount can
      # mount over while it runs.
      systemd.services.growpart.environment.TMPDIR = "/run";
      # Discards free space back to Ceph so the RBD volumes stay thin.
      services.fstrim.enable = true;

      # /tmp in RAM rather than a node-local emptyDisk, so live migrations
      # don't have to block-copy a writable scratch disk without post-copy.
      # Capped at 4G (25% of the 16Gi guest) so runaway temp files can't push
      # the Burstable VM far past its 8Gi request or bloat migration RAM;
      # unused capacity takes no memory, cold pages spill to zram, and
      # everything in /tmp is wiped on reboot.
      boot.tmp = {
        useTmpfs = true;
        tmpfsSize = "4G";
      };

      # The VM requests 8Gi from the node but the guest sees 16Gi. Free page
      # reporting (on by default in KubeVirt) returns freed pages to the host;
      # DAMON_RECLAIM frees pages idle for 10 minutes so cold page cache doesn't
      # sit on host memory; zram gives reclaim a cheap place for cold anonymous
      # pages.
      zramSwap = {
        enable = true;
        memoryPercent = 50;
      };
      boot.kernelParams = [
        "damon_reclaim.enabled=Y"
        "damon_reclaim.min_age=600000000"
        "damon_reclaim.wmarks_high=1000"
      ];

      # Keep Nix builds and daemon scratch on the root disk rather than the
      # 4G /tmp tmpfs. Nix 2.35 defaults local-store builds to /nix/var/nix/builds,
      # and pinning it here makes that explicit.
      systemd.services.nix-daemon.environment.TMPDIR = "/var/tmp";
      nix = {
        settings = {
          build-dir = "/nix/var/nix/builds";
          experimental-features = [
            "nix-command"
            "flakes"
          ];
        };
        gc = {
          automatic = true;
          dates = "weekly";
          options = "--delete-older-than 14d";
        };
        optimise.automatic = true;
      };
    };
}

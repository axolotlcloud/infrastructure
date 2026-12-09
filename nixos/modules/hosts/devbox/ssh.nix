# SSH into the devbox: the Herdr apps (desktop and mobile) reach herdr-core
# over it, and nothing else is published.
{
  den.aspects.devbox.nixos = {
    # Clients may forward to the VM (-L), but nothing in the VM can open a
    # connection back to the client (-R, agent forwarding): agents run here
    # unattended.
    services.openssh = {
      enable = true;
      settings = {
        PasswordAuthentication = false;
        KbdInteractiveAuthentication = false;
        PermitRootLogin = "prohibit-password";
        AllowAgentForwarding = false;
        AllowTcpForwarding = "local";
        AllowStreamLocalForwarding = "local";
        X11Forwarding = false;
      };
      # Kept on the /home volume so rebuilding the root disk doesn't change
      # the host's identity for every client.
      hostKeys = [
        {
          type = "ed25519";
          path = "/home/.ssh-host-keys/ssh_host_ed25519_key";
        }
        {
          type = "mldsa44-ed25519";
          path = "/home/.ssh-host-keys/ssh_host_mldsa44_ed25519_key";
        }
        {
          type = "rsa";
          bits = 4096;
          path = "/home/.ssh-host-keys/ssh_host_rsa_key";
        }
      ];
      # Only the keys in this flake log in: an agent can't add its own to
      # ~/.ssh/authorized_keys.
      authorizedKeysInHomedir = false;
    };
    systemd.services.sshd-keygen.unitConfig.RequiresMountsFor = [ "/home" ];
    systemd.services.sshd.unitConfig.RequiresMountsFor = [ "/home" ];

    # There's no sudo. Root logs in only with the YubiKeys, which are never
    # forwarded into the VM, as a way in when comin can't deploy a fix.
    users.mutableUsers = false;
    users.users.root.openssh.authorizedKeys.keyFiles = [ ../../../resources/authorized_keys ];
  };
}

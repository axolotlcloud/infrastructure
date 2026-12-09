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
    };

    # There's no sudo. Root logs in only with the YubiKeys, which are never
    # forwarded into the VM, as a way in when comin can't deploy a fix.
    users.mutableUsers = false;
    users.users.root.openssh.authorizedKeys.keyFiles = [ ../../../resources/authorized_keys ];
  };
}

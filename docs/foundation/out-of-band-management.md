---
icon: lucide/cog
---

# Out-of-Band Management

For management of server nodes, each node has a [Sipeed NanoKVM (PCIe)](https://wiki.sipeed.com/hardware/en/kvm/NanoKVM_PCIe/introduction.html) for KVM over IP capabilities. These allow for remote access to stop/start the server, to flash ISOs, to access the BIOS, and of course, to interact with the OS. Even if the OS is frozen or the machine is powered off, we are still able to remotely log in and manage it.

`kubectl` on the devbox can read cluster state, except Secrets and Crossplane's Entra ID and secret store resources, and can set the refresh annotation on Argo CD applications without a grant. It cannot exec into or port-forward to pods. Other changes to the cluster require time-limited [jita](https://github.com/axolotlcloud/jita) grants approved by a user. The NanoKVM out-of-band path (VLAN 199) is not reachable from agents, so console recovery is done by a maintainer at a workstation.

![OOBM](../assets/oobm.png)

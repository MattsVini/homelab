# Homelab

A fully virtual lab running on my laptop with KVM/QEMU and libvirt: a Debian router with a firewall,
three isolated networks, two web servers, two Linux desktops and the hosting panels from Infinite.
**Nothing here is physical:** the "switches" are Linux bridges and the router is a VM.

I built it to practice the things an infrastructure and support job actually involves: networking,
firewalls, DNS/DHCP, SSH, provisioning, containers, and, above all, troubleshooting when something
doesn't boot.

## Topology

```
              internet
                 │
      laptop (wlan0, NAT + ufw)
                 │  hl-wan 10.10.0.0/24
           ┌─────┴─────┐
           │ hl-router │  10.10.0.2  nftables firewall, NAT, DHCP + DNS (dnsmasq)
           └──┬─────┬──┘
   hl-lan     │     │  hl-dmz 10.30.0.0/24
 10.20.0.0/24 │     ├── wordpress     10.30.0.10  Apache, MariaDB, PHP, WordPress
      │             ├── infinite-os   10.30.0.20  Debian + Podman + Infinite OS
      │             └── infinite-ez   10.30.0.30  openSUSE MicroOS + Infinite Ez
      ├── ubuntu-desktop  10.20.0.10  Ubuntu 24.04 + XFCE + Firefox + Apache/PHP + Infinite OS
      └── debian-desktop  10.20.0.20  Debian 13 + XFCE + Firefox + Apache/PHP + Infinite OS
```

| VM | RAM | Disk | Role |
|---|---|---|---|
| `hl-router` | 512 MiB | 8 GiB | Router, firewall, DHCP and DNS for the lab |
| `wordpress` | 1.5 GiB | 20 GiB | WordPress installed by hand (LAMP stack) |
| `infinite-os` | 1 GiB | 20 GiB | Infinite OS (hosting panel) in a Podman container |
| `infinite-ez` | 2 GiB | 20 + 20 GiB | Infinite Ez (container platform), data disk on `/var/data` |
| `ubuntu-desktop` | 2 GiB | 25 GiB | Desktop client: GUI, a PHP site and Infinite OS |
| `debian-desktop` | 2 GiB | 25 GiB | Desktop client: GUI, a PHP site and Infinite OS |

## How it is built

Everything is **infrastructure as code**: running one script recreates the whole lab from official
cloud images.

| Piece | Tool | File |
|---|---|---|
| Virtual networks (bridges) | libvirt network XML | `networks/hl-*.xml` |
| VM creation | `virt-install` + cloud images (qcow2) | `scripts/deploy.sh` |
| First-boot setup (users, packages, config) | cloud-init (Debian, Ubuntu) and Combustion (MicroOS) | `cloud-init/<vm>/` |
| Credentials | Generated on the first run, kept out of Git | `secrets/homelab.env` (ignored) |
| SSH access | One ed25519 key, jump through the router | `ssh_config`, `keys/` (ignored) |
| Memory juggling | Start/stop groups of VMs | `scripts/perfil.sh` |
| Panel access from the laptop | SSH tunnels to `localhost` | `scripts/tunnels.sh` |

What `deploy.sh` does, in order:

1. Creates the SSH key and random passwords if they don't exist yet (password hashes with `openssl passwd -6`).
2. Defines and starts the three libvirt networks.
3. Fills the cloud-init templates with those values (`envsubst`) and builds a seed ISO for each VM.
4. Creates each VM with `virt-install`, using fixed MAC addresses so the router's DHCP gives every VM a fixed IP.
5. Waits until SSH answers, then waits for cloud-init to finish, and **stops with an error if cloud-init failed**
   instead of carrying on as if everything was fine.

It is idempotent: running it again only creates what is missing.

## Network rules

The router runs **nftables** with a default-drop policy on `input` and `forward`.

- **DMZ** (public-facing servers): can reach the internet, but **cannot** reach the LAN, the laptop or my home network.
- **LAN** (trusted clients): can reach the DMZ, the internet and the home network.
- **Inbound:** only ports 80 and 443 on the router are forwarded (DNAT) to `wordpress`.
- **Router itself:** accepts DNS/DHCP only from LAN and DMZ, SSH only from WAN and LAN, and ICMP.
- **Admin panels:** from the laptop, only through SSH tunnels. The Infinite OS panels on the desktops are
  open inside the LAN, and the Ez panel (`https://10.30.0.30:3141`) is reachable from the LAN.
- **dnsmasq** serves DHCP and DNS for `homelab.lan`, so VMs reach each other by name.

The laptop's own firewall (`ufw`) blocks forwarding by default, so the VMs had no internet at first.
I had to allow it explicitly:

```bash
sudo ufw route allow in on virbr-hlwan out on wlan0
sudo ufw route allow in on virbr-hlwan out on enp7s0
```

To undo: `sudo ufw status numbered` and `sudo ufw delete <number>`.

## Usage

| To... | Command or address |
|---|---|
| Build everything, or complete what is missing | `scripts/deploy.sh` |
| Choose which VMs are running | `scripts/perfil.sh desktops` or `scripts/perfil.sh servidores` |
| Shut down all VMs (router last) | `scripts/perfil.sh desligar` |
| See a desktop's screen | `virt-viewer -c qemu:///system ubuntu-desktop` |
| Open WordPress | <http://10.10.0.2> |
| Open the Infinite panels | `scripts/tunnels.sh`, then <https://localhost:1618> (OS) and <https://localhost:3141> (Ez) |
| SSH into a VM | `ssh -F ssh_config hl-router` (or `wordpress`, `infinite-os`, `infinite-ez`) |
| List VMs | `virsh -c qemu:///system list --all` |
| Delete everything | `scripts/destroy.sh` (keeps images, keys and passwords) |

All six VMs don't fit comfortably in 15 GiB of RAM at the same time, so `perfil.sh` switches between a
"desktops" profile and a "servers" profile. `deploy.sh` marks the servers to start on boot; on my machine
I turned that off (`virsh autostart --disable <vm>`) because they were slowing the laptop down when I
wasn't using the lab.

The panels use self-signed certificates, so a browser warning is expected.

## Infinite software tested

| Product | License | Status |
|---|---|---|
| Infinite OS | Open source (EPL 2.0) | Installed, `latest` image |
| Infinite Ez | Closed source, free up to 10 containers | Installed, **v0.1.4** (pre-release) |
| Infinite Bz | No published license | Not installed: not released yet |

Tests: on Infinite OS, a WordPress installed from its Marketplace. On Ez, an `nginx:alpine` container
at `web.homelab.lan`. Those names don't exist in the laptop's DNS, so the sites only answer when the
`Host` header is set:

```bash
curl -H "Host: web.homelab.lan" http://127.0.0.1/
```

## Problems I hit (and how I solved them)

This is the part I learned the most from. Each problem is written as: what I saw, why it happened,
how it was fixed, and what I took from it.

### 1. VMs had network, but no internet
- **Symptom:** inside the VMs, `ping 1.1.1.1` worked, but `apt update` and any HTTPS request hung until timeout.
- **Cause:** the laptop's firewall (`ufw`) has a default policy of **dropping forwarded traffic**. Ping still worked
  because `ufw` allows ICMP by default, so it looked like the network was fine.
- **How I found it:** `journalctl -k` on the laptop showed `UFW BLOCK` lines for traffic coming from the lab's WAN bridge.
- **Fix:** two `ufw route allow` rules, from the lab bridge to the Wi-Fi and to the Ethernet interface (see *Network rules*).
- **Lesson:** a successful ping does not prove the internet works. Test the real protocol (`curl https://...`) and read the firewall log.

### 2. Infinite Ez would not install on newer versions
- **Symptom:** `sys-install` of Ez v0.1.5 and v0.1.9 stopped with `InvalidCgroupDelegateConfPath`.
- **Cause (probable):** the installer validates the path `/etc/systemd/system/user@.service.d/delegate.conf` and
  seems to reject the `@`, even though that is the correct systemd path. I could not confirm it in the source,
  because Ez is closed source.
- **Fix:** pinned **v0.1.4**, the last version that installed cleanly.
- **Lesson:** when a pre-release breaks, pin a version that works, write down why, and test upgrades on a fresh VM first.

### 3. MicroOS VM stuck in a boot loop
- **Symptom:** the `infinite-ez` VM would start, stay up for about a second, and go down again, over and over.
  It never stayed up long enough to get an IP or accept SSH.
- **Cause:** first-boot setup on MicroOS uses **Combustion**, not cloud-init. My script ran `useradd -G wheel`, but the
  MicroOS image has **no `wheel` group**, so the script failed, and a failed Combustion run makes the system reboot and retry.
- **Where to look:** the serial console (`virsh console infinite-ez`), since SSH never comes up in a boot loop.
- **Fix:** removed the `wheel` group and gave sudo through `/etc/sudoers.d/admin`. I also switched to the
  `ContainerHost-kvm-and-xen` image recommended by the Ez wiki (the OpenStack image also looped; cause not confirmed).
- **Lesson:** the serial console shows errors that never reach SSH, because SSH never comes up.

### 4. Ez used the CD drive as its data disk
- **Symptom:** Ez's installer picked the wrong device for `/var/data`.
- **Cause:** the VM had a virtual CD drive (the Combustion seed ISO) still attached, and the installer saw it as a disk.
- **Fix:** removed the CD drive from the VM after first boot, leaving only the real 20 GiB data disk.
- **Lesson:** check `lsblk` before letting an installer choose disks for you.

### 5. SELinux blocked the Ez binary
- **Symptom:** systemd refused to start the Ez service with a permission error, even as root.
- **Cause:** MicroOS ships with SELinux enforcing, and a binary downloaded into `/var/infinite` gets a label that services
  are not allowed to execute.
- **Fix:** labeled it with `chcon -t bin_t`. After that, the Ez installer itself disables SELinux (`selinux=0` on the kernel line).
- **Lesson:** "permission denied" as root on an SELinux system usually means a wrong label, not wrong file permissions.

### 6. User `admin` was not created on Ubuntu
- **Symptom:** SSH as `admin` failed on `ubuntu-desktop`, while the same cloud-init worked on Debian.
- **Cause:** Ubuntu already has a group called `admin`, so cloud-init could not create a user with the same name as its primary group.
- **Fix:** `primary_group: users` in the Ubuntu cloud-init file.
- **Lesson:** `/var/log/cloud-init-output.log` shows exactly which step failed. Same config, different distro, different result.

### 7. Firefox showed a black window on Ubuntu
- **Symptom:** Firefox opened, but the window stayed black.
- **Cause (probable):** hardware graphics acceleration inside a VM without a real GPU. Not confirmed.
- **Fix:** `LIBGL_ALWAYS_SOFTWARE=1` and `MOZ_WEBRENDER=0`, forcing software rendering.

### 8. Debian desktop had no display
- **Symptom:** the Debian VM booted, but the graphical session never appeared.
- **Cause:** the Debian **cloud** kernel is made for servers and ships without video drivers.
- **Fix:** provisioning installs the regular kernel. Since the new kernel is only used after a reboot, the Infinite OS
  container is created by a service on the next boot (`hl-infinite-os.service`).

### 9. `virsh shutdown` did not turn the desktops off
- **Symptom:** the VMs kept running after `virsh shutdown`, so the RAM was never freed.
- **Cause:** the virtual power button is handled by XFCE, which only opens its logout dialog and waits for a click.
- **Fix:** `perfil.sh` powers the desktops off over SSH (`sudo systemctl poweroff`) and only falls back to `virsh shutdown`.

### 10. The deploy script said "done" when it wasn't
- **Symptom:** early versions finished successfully even when a VM's cloud-init had failed halfway.
- **Fix:** `deploy.sh` now waits for `cloud-init status --wait` and **stops with an error** if the status is not `done`.
- **Lesson:** an automation that hides failures is worse than one that stops.

## Troubleshooting checklist

- **VM doesn't boot:** `virsh -c qemu:///system console <vm>` (exit with `Ctrl+]`).
- **Packages don't install:** check for `UFW BLOCK` in `journalctl -k` on the laptop.
- **Provisioning went wrong:** `/var/log/cloud-init-output.log` inside the VM.
- **Ez service:** `sudo journalctl -u ez`, and `sudo ./ez <command>` inside `/var/infinite`.

## How it was built

This is one of three homelabs I have built. The other two I set up on my own, without AI. For this one I
used an AI coding assistant (Claude Code) to write the scripts and cloud-init files. I decided what the lab
should have, ran it on my machine, ran into the problems above, and worked through them. I use this README
as my own notes, so I can explain every part of it. Script comments are in Portuguese.

## Stack

KVM/QEMU · libvirt · virt-install · cloud-init · Combustion · Debian 13 · Ubuntu 24.04 · openSUSE MicroOS ·
nftables · dnsmasq · ufw · Podman · Apache · MariaDB · PHP · WordPress · SSH

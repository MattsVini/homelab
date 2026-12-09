#!/usr/bin/env bash
# Remove VMs, discos e switches do homelab (mantém images/, keys/ e secrets/).
set -uo pipefail
export LIBVIRT_DEFAULT_URI=qemu:///system
read -rp "Apagar todas as VMs do homelab e as redes hl-*? Digite 'sim': " ok; [[ $ok == sim ]] || exit 1
for vm in debian-desktop ubuntu-desktop infinite-ez infinite-os wordpress hl-router; do
  virsh destroy "$vm" 2>/dev/null
  virsh undefine "$vm" --nvram --remove-all-storage 2>/dev/null
  virsh vol-delete --pool default "$vm-seed.iso" 2>/dev/null
done
for net in hl-dmz hl-lan hl-wan; do virsh net-destroy "$net" 2>/dev/null; virsh net-undefine "$net" 2>/dev/null; done
rm -f "$(dirname "$0")/../build/known_hosts"
echo "Removido. (imagem base debian-13-base.qcow2 continua no pool)"

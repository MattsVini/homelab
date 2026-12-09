#!/usr/bin/env bash
# Troca quais VMs ficam ligadas, para caber na memória do PC.
#   perfil.sh desktops   -> liga Ubuntu e Debian; desliga wordpress e infinite-ez
#   perfil.sh servidores -> liga wordpress e infinite-ez; desliga Ubuntu e Debian
#   perfil.sh desligar   -> desliga todas as VMs
# hl-router e infinite-os são ligados nos dois primeiros perfis.
set -uo pipefail
export LIBVIRT_DEFAULT_URI=qemu:///system
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

case "${1:-}" in
  desktops)   liga=(hl-router infinite-os ubuntu-desktop debian-desktop); desliga=(wordpress infinite-ez) ;;
  servidores) liga=(hl-router infinite-os wordpress infinite-ez); desliga=(ubuntu-desktop debian-desktop) ;;
  # O roteador por último: o SSH das outras VMs passa por ele.
  desligar)   liga=(); desliga=(ubuntu-desktop debian-desktop wordpress infinite-ez infinite-os hl-router) ;;
  *) echo "Uso: $0 desktops|servidores|desligar"; exit 1 ;;
esac

for vm in "${desliga[@]}"; do
  [[ $(virsh domstate "$vm" 2>/dev/null) == running ]] || continue
  echo "Desligando $vm..."
  # Nos desktops, o botão de energia virtual só abre o diálogo de sessão do XFCE; por isso, SSH.
  ssh -F "$ROOT/ssh_config" -o ConnectTimeout=8 -o BatchMode=yes "$vm" 'sudo systemctl poweroff' 2>/dev/null \
    || virsh shutdown "$vm" >/dev/null
done
for vm in "${desliga[@]}"; do
  for _ in $(seq 1 40); do [[ $(virsh domstate "$vm" 2>/dev/null) != running ]] && break; sleep 3; done
done
for vm in "${liga[@]}"; do
  [[ $(virsh domstate "$vm" 2>/dev/null) == running ]] && continue
  echo "Ligando $vm..."; virsh start "$vm" >/dev/null
done
virsh list --all

#!/usr/bin/env bash
# Pós-instalação das VMs da Infinite: cria as contas e instala o Infinite Ez.
# Idempotente: o que já estiver pronto é mantido. Rodado no fim do deploy.sh.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export LIBVIRT_DEFAULT_URI=qemu:///system
SECRETS="$ROOT/secrets/homelab.env"

log() { printf '\n==> %s\n' "$*"; }
vm() { ssh -F "$ROOT/ssh_config" -o ConnectTimeout=8 -o BatchMode=yes "$@"; }
wait_vm() { for _ in $(seq 1 60); do vm "$1" true &>/dev/null && return 0; sleep 5; done; log "ERRO: sem SSH em $1"; return 1; }

# ---------- credenciais (a Infinite exige um caractere especial na senha) ----------
gen() { echo "$(openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | head -c 20)aA1@"; }
umask 077
grep -q '^INFINITE_OS_PASS=' "$SECRETS" || printf 'INFINITE_OS_USER=hladmin\nINFINITE_OS_PASS=%s\n' "$(gen)" >> "$SECRETS"
grep -q '^INFINITE_EZ_PASS=' "$SECRETS" || printf 'INFINITE_EZ_USER=hladmin\nINFINITE_EZ_PASS=%s\n' "$(gen)" >> "$SECRETS"
set -a; source "$SECRETS"; set +a

# ---------- Infinite OS: conta de administrador ----------
wait_vm infinite-os
if vm infinite-os 'sudo podman exec infinite-os /infinite/os account get' | grep -q "\"username\":\"$INFINITE_OS_USER\""; then
  log "Infinite OS: conta já existe"
else
  log "Infinite OS: criando conta"
  vm infinite-os "sudo podman exec infinite-os /infinite/os account create -u '$INFINITE_OS_USER' -p '$INFINITE_OS_PASS'" >/dev/null
fi

# ---------- Infinite OS nos desktops com interface gráfica ----------
for desk in ubuntu-desktop debian-desktop; do
  [[ $(virsh domstate "$desk" 2>/dev/null) == running ]] || continue
  wait_vm "$desk"
  log "Infinite OS em $desk: aguardando o contêiner"
  for _ in $(seq 1 60); do
    vm "$desk" 'sudo podman exec infinite-os /infinite/os account get' &>/dev/null && break
    sleep 5
  done
  if vm "$desk" 'sudo podman exec infinite-os /infinite/os account get' | grep -q "\"username\":\"$INFINITE_OS_USER\""; then
    log "Infinite OS em $desk: conta já existe"
  else
    log "Infinite OS em $desk: criando conta"
    vm "$desk" "sudo podman exec infinite-os /infinite/os account create -u '$INFINITE_OS_USER' -p '$INFINITE_OS_PASS'" >/dev/null
  fi
done

# ---------- Infinite Ez ----------
if [[ $(virsh domstate infinite-ez) != running ]]; then
  log "Infinite Ez está desligado (scripts/perfil.sh), pulando"
  exit 0
fi
wait_vm infinite-ez
if vm infinite-ez 'sudo systemctl is-active -q ez' &>/dev/null; then
  log "Infinite Ez: serviço já ativo"
else
  # O instalador trata qualquer disco extra como disco de dados, inclusive o CD do
  # Combustion. O drive precisa sair da VM antes do sys-install (hot-unplug não existe em SATA).
  if virsh domblklist infinite-ez | grep -q '^ *sda '; then
    log "Infinite Ez: removendo drive de CD"
    virsh shutdown infinite-ez >/dev/null
    for _ in $(seq 1 30); do [[ $(virsh domstate infinite-ez) == "shut off" ]] && break; sleep 3; done
    virsh detach-disk infinite-ez sda --config >/dev/null
    virsh start infinite-ez >/dev/null
    wait_vm infinite-ez
  fi

  log "Infinite Ez: rodando sys-install (a VM reinicia sozinha)"
  # bin_t: com SELinux em Enforcing, o systemd não executa binários rotulados como var_t.
  vm infinite-ez 'sudo chown root:root /var/infinite/ez; sudo chcon -t bin_t /var/infinite/ez; cd /var/infinite;
    (sudo setsid nohup ./ez sys-install > /tmp/ez-install.log 2>&1 < /dev/null &)' || true
  for _ in $(seq 1 60); do
    vm infinite-ez 'sudo ss -ltn | grep -q ":3141"' &>/dev/null && break
    sleep 10
  done
  vm infinite-ez 'sudo ss -ltn | grep -q ":3141"' \
    || { log "ERRO: painel do Ez não subiu"; vm infinite-ez 'tail -5 /tmp/ez-install.log; sudo journalctl -u ez -n 10 --no-pager' || true; exit 1; }
fi

if vm infinite-ez 'cd /var/infinite; sudo ./ez account get' | grep -q "\"username\":\"$INFINITE_EZ_USER\""; then
  log "Infinite Ez: conta já existe"
else
  log "Infinite Ez: criando conta"
  vm infinite-ez "cd /var/infinite; sudo ./ez account create -u '$INFINITE_EZ_USER' -p '$INFINITE_EZ_PASS'" >/dev/null
fi

log "Infinite OS e Infinite Ez prontos. Senhas em $SECRETS"

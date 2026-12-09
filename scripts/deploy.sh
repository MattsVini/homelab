#!/usr/bin/env bash
# Provisiona o homelab: 3 switches virtuais (libvirt), VM roteador e VM WordPress.
# Idempotente: o que já existe é mantido. Não precisa de sudo (usuário no grupo libvirt).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export LIBVIRT_DEFAULT_URI=qemu:///system
POOL=default
BASE_IMG="$ROOT/images/debian-13-genericcloud-amd64.qcow2"
BASE_VOL=debian-13-base.qcow2
KEY="$ROOT/keys/homelab_ed25519"
SECRETS="$ROOT/secrets/homelab.env"
BUILD="$ROOT/build"
ROUTER_WAN_IP=10.10.0.2
SSH_CFG="$ROOT/ssh_config"
SSH_OPTS=(-F "$SSH_CFG" -o ConnectTimeout=5 -o BatchMode=yes)

log() { printf '\n==> %s\n' "$*"; }

# ---------- pré-requisitos ----------
[[ -f $BASE_IMG ]] || { log "Baixando imagem Debian 13"; mkdir -p "$ROOT/images";
  curl -fSL -o "$BASE_IMG" https://cloud.debian.org/images/cloud/trixie/latest/debian-13-genericcloud-amd64.qcow2; }
[[ -f $KEY ]] || { mkdir -p "$ROOT/keys"; chmod 700 "$ROOT/keys"; ssh-keygen -q -t ed25519 -N '' -C homelab -f "$KEY"; }
mkdir -p "$BUILD" "$ROOT/secrets"; chmod 700 "$ROOT/secrets"

if [[ ! -f $SECRETS ]]; then
  log "Gerando segredos em $SECRETS"
  gen() { openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | head -c "$1"; }
  umask 077
  cat > "$SECRETS" <<EOF
ADMIN_PASS=$(gen 20)
DB_PASS=$(gen 24)
WP_ADMIN_USER=wpadmin
WP_ADMIN_PASS=$(gen 20)
WP_ADMIN_EMAIL=admin@homelab.lan
WP_HOST=$ROUTER_WAN_IP
EOF
fi
set -a; source "$SECRETS"; set +a
export SSH_PUBKEY="$(cat "$KEY.pub")"
export ADMIN_PASS_HASH="$(openssl passwd -6 "$ADMIN_PASS")"

# ---------- switches virtuais ----------
for net in hl-wan hl-lan hl-dmz; do
  if ! virsh net-info "$net" &>/dev/null; then
    log "Criando switch $net"; virsh net-define "$ROOT/networks/$net.xml"
  fi
  # sem pipe para grep -q: com pipefail, o SIGPIPE no virsh daria falso negativo
  [[ $(virsh net-info "$net") =~ Active:[[:space:]]*yes ]] || virsh net-start "$net"
  virsh net-autostart "$net" >/dev/null
done

# ---------- imagem base no pool ----------
if ! virsh vol-info --pool $POOL $BASE_VOL &>/dev/null; then
  log "Enviando imagem base para o pool"
  virsh vol-create-as $POOL $BASE_VOL "$(stat -c %s "$BASE_IMG")" --format qcow2
  virsh vol-upload --pool $POOL $BASE_VOL "$BASE_IMG"
fi

# ---------- imagem base do openSUSE MicroOS (exigida pelo Infinite Ez) ----------
# Imagem indicada na wiki do Ez. Configurada no 1o boot pelo Combustion, não por cloud-init.
MICROOS_IMG="$ROOT/images/openSUSE-MicroOS-ContainerHost-kvm-and-xen.qcow2"
MICROOS_VOL=microos-kvm-base.qcow2
MICROOS_URL=https://download.opensuse.org/tumbleweed/appliances/openSUSE-MicroOS.x86_64-ContainerHost-kvm-and-xen.qcow2
if [[ ! -f $MICROOS_IMG ]]; then
  log "Baixando imagem openSUSE MicroOS"
  curl -fSL -o "$MICROOS_IMG.part" "$MICROOS_URL"
  sum="$(curl -fsSL "$MICROOS_URL.sha256" | awk '{print $1}')"
  echo "$sum  $MICROOS_IMG.part" | sha256sum -c -
  mv "$MICROOS_IMG.part" "$MICROOS_IMG"
fi
if ! virsh vol-info --pool $POOL $MICROOS_VOL &>/dev/null; then
  log "Enviando imagem MicroOS para o pool"
  virsh vol-create-as $POOL $MICROOS_VOL "$(stat -c %s "$MICROOS_IMG")" --format qcow2
  virsh vol-upload --pool $POOL $MICROOS_VOL "$MICROOS_IMG"
fi

# ---------- imagem base do Ubuntu 24.04 LTS ----------
UBUNTU_FILE=ubuntu-24.04-server-cloudimg-amd64.img
UBUNTU_IMG="$ROOT/images/$UBUNTU_FILE"
UBUNTU_VOL=ubuntu-2404-base.qcow2
UBUNTU_URL=https://cloud-images.ubuntu.com/releases/24.04/release
if [[ ! -f $UBUNTU_IMG ]]; then
  log "Baixando imagem Ubuntu 24.04"
  curl -fSL -o "$UBUNTU_IMG.part" "$UBUNTU_URL/$UBUNTU_FILE"
  sum="$(curl -fsSL "$UBUNTU_URL/SHA256SUMS" | awk -v f="*$UBUNTU_FILE" '$2 == f {print $1}')"
  [[ -n $sum ]] || { log "ERRO: checksum do Ubuntu não encontrado"; exit 1; }
  echo "$sum  $UBUNTU_IMG.part" | sha256sum -c -
  mv "$UBUNTU_IMG.part" "$UBUNTU_IMG"
fi
if ! virsh vol-info --pool $POOL $UBUNTU_VOL &>/dev/null; then
  log "Enviando imagem Ubuntu para o pool"
  virsh vol-create-as $POOL $UBUNTU_VOL "$(stat -c %s "$UBUNTU_IMG")" --format qcow2
  virsh vol-upload --pool $POOL $UBUNTU_VOL "$UBUNTU_IMG"
fi

# ---------- helper de criação de VM ----------
# [VM_BASE=vol VM_OS=variante VM_GUI=1] create_vm <nome> <ram MiB> <vcpus> <disco GiB> <envsubst vars> <args --network...>
create_vm() {
  local name=$1 ram=$2 cpus=$3 disk=$4 vars=$5; shift 5
  if virsh dominfo "$name" &>/dev/null; then log "$name já existe, mantendo"; return; fi
  log "Criando VM $name"
  local d="$BUILD/$name"; rm -rf "$d"; mkdir -p "$d"
  local src="$ROOT/cloud-init/${name#hl-}" # hl-router usa cloud-init/router
  if [[ -f $src/combustion-script ]]; then # MicroOS: disco com rótulo "combustion"
    mkdir -p "$d/iso/combustion"
    envsubst "$vars" < "$src/combustion-script" > "$d/iso/combustion/script"
    chmod 700 "$d/iso/combustion/script"
    xorriso -as genisoimage -quiet -output "$d/seed.iso" -volid combustion -joliet -rock "$d/iso" 2>/dev/null
  else
    envsubst "$vars" < "$src/user-data" > "$d/user-data"
    cp "$src/network-config" "$d/network-config"
    printf 'instance-id: %s-%s\nlocal-hostname: %s\n' "$name" "$(date +%s)" "$name" > "$d/meta-data"
    xorriso -as genisoimage -quiet -output "$d/seed.iso" -volid cidata -joliet -rock \
      "$d/user-data" "$d/meta-data" "$d/network-config" 2>/dev/null
    chmod 600 "$d/user-data"
  fi

  virsh vol-delete --pool $POOL "$name-seed.iso" &>/dev/null || true
  virsh vol-create-as $POOL "$name-seed.iso" "$(stat -c %s "$d/seed.iso")" --format raw >/dev/null
  virsh vol-upload --pool $POOL "$name-seed.iso" "$d/seed.iso"
  virsh vol-create-as $POOL "$name.qcow2" "${disk}G" --format qcow2 \
    --backing-vol "${VM_BASE:-$BASE_VOL}" --backing-vol-format qcow2 >/dev/null

  local gfx=(--graphics none) autostart=(--autostart)
  if [[ -n ${VM_GUI:-} ]]; then # desktops têm tela e não ligam com o PC, para poupar memória
    gfx=(--graphics spice --video virtio --channel spicevmc); autostart=()
  fi
  virt-install --name "$name" --memory "$ram" --vcpus "$cpus" --cpu host-passthrough \
    --os-variant "${VM_OS:-debian13}" --import --boot uefi \
    --disk vol=$POOL/$name.qcow2,bus=virtio \
    --disk vol=$POOL/$name-seed.iso,device=cdrom \
    "$@" \
    "${gfx[@]}" --console pty,target_type=serial \
    --noautoconsole "${autostart[@]}"
}

wait_ssh() { # wait_ssh <descr> <ssh args...>
  local what=$1; shift
  # VM desligada de propósito (ver scripts/perfil.sh) não é erro
  if [[ $(virsh domstate "$1") != running ]]; then log "$what está desligada, pulando"; return 0; fi
  log "Aguardando $what (SSH + cloud-init)"
  for _ in $(seq 1 90); do
    ssh "${SSH_OPTS[@]}" "$@" true &>/dev/null && break; sleep 5
  done
  ssh "${SSH_OPTS[@]}" "$@" true # falha aqui se o SSH nunca subiu
  ssh "${SSH_OPTS[@]}" "$@" 'command -v cloud-init >/dev/null' || return 0 # MicroOS usa Combustion
  ssh "${SSH_OPTS[@]}" "$@" 'sudo cloud-init status --wait >/dev/null; sudo cloud-init status --long | head -3'
  # cloud-init com erro (ex.: sem internet para instalar pacotes) deve parar o deploy
  ssh "${SSH_OPTS[@]}" "$@" 'sudo cloud-init status | grep -q "status: done"' \
    || { log "ERRO: cloud-init falhou em $what. Veja /var/log/cloud-init-output.log na VM"; exit 1; }
}

# ---------- roteador ----------
create_vm hl-router 512 1 8 '${ADMIN_PASS_HASH} ${SSH_PUBKEY}' \
  --network network=hl-wan,mac=52:54:00:10:00:02,model=virtio \
  --network network=hl-lan,mac=52:54:00:20:00:01,model=virtio \
  --network network=hl-dmz,mac=52:54:00:30:00:01,model=virtio
wait_ssh "hl-router" hl-router

# ---------- WordPress ----------
create_vm wordpress 1536 2 20 \
  '${ADMIN_PASS_HASH} ${SSH_PUBKEY} ${DB_PASS} ${WP_ADMIN_USER} ${WP_ADMIN_PASS} ${WP_ADMIN_EMAIL} ${WP_HOST}' \
  --network network=hl-dmz,mac=52:54:00:30:00:10,model=virtio
wait_ssh "wordpress" wordpress

# ---------- Infinite OS (Debian + Podman) ----------
create_vm infinite-os 1024 2 20 '${ADMIN_PASS_HASH} ${SSH_PUBKEY}' \
  --network network=hl-dmz,mac=52:54:00:30:00:20,model=virtio
wait_ssh "infinite-os" infinite-os

# ---------- Infinite Ez (openSUSE MicroOS + disco de dados sem formatar) ----------
VM_BASE=$MICROOS_VOL VM_OS=opensusetumbleweed create_vm infinite-ez 2048 2 20 '${ADMIN_PASS_HASH} ${SSH_PUBKEY}' \
  --disk pool=$POOL,size=20,format=qcow2,bus=virtio \
  --network network=hl-dmz,mac=52:54:00:30:00:30,model=virtio
wait_ssh "infinite-ez" infinite-ez

# ---------- Desktops na LAN (XFCE). Reiniciam uma vez para carregar kernel e interface ----------
finish_desktop() {
  local vm=$1
  wait_ssh "$vm" "$vm"
  [[ $(virsh domstate "$vm") == running ]] || return 0
  ssh "${SSH_OPTS[@]}" "$vm" 'test -f /var/lib/hl-primeiro-boot' && return 0
  log "Reiniciando $vm para abrir a interface gráfica"
  ssh "${SSH_OPTS[@]}" "$vm" 'sudo touch /var/lib/hl-primeiro-boot'
  ssh "${SSH_OPTS[@]}" "$vm" 'sudo systemctl reboot' || true; sleep 20
  wait_ssh "$vm" "$vm"
}
VM_GUI=1 VM_BASE=$UBUNTU_VOL VM_OS=ubuntu24.04 create_vm ubuntu-desktop 2048 2 25 '${ADMIN_PASS_HASH} ${SSH_PUBKEY}' \
  --network network=hl-lan,mac=52:54:00:20:00:10,model=virtio
finish_desktop ubuntu-desktop

VM_GUI=1 create_vm debian-desktop 2048 2 25 '${ADMIN_PASS_HASH} ${SSH_PUBKEY}' \
  --network network=hl-lan,mac=52:54:00:20:00:20,model=virtio
finish_desktop debian-desktop

"$ROOT/scripts/setup-infinite.sh"

log "Pronto. WordPress: http://$WP_HOST  (admin: $WP_ADMIN_USER, senha em $SECRETS)"

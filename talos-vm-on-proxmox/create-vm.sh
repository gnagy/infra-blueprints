#!/bin/bash
# Creates and starts one Talos VM on Proxmox: UEFI without Secure Boot, the system disk imported from a Talos
# nocloud image, a static address on a cloud-init drive, optionally a data disk with a fixed WWN.
#   VMID=120 NAME=k1 IMAGE=local:import/talos-….qcow2 ./create-vm.sh
# The address is 192.168.1.<VMID>. The VM answers on the Talos API in maintenance mode about 25 s later.
set -euo pipefail
: "${VMID:?}" "${NAME:?}" "${IMAGE:?set IMAGE to the volume download-image.sh printed}"
PROXMOX=${PROXMOX:-root@192.168.1.10}
STORAGE=${STORAGE:-local-zfs}
NET_PREFIX=${NET_PREFIX:-192.168.1}
GATEWAY=${GATEWAY:-192.168.1.1}
DNS=${DNS:-192.168.1.1}
SEARCH=${SEARCH:-lab.example.com}
CORES=${CORES:-2}
MEMORY=${MEMORY:-4096}         # MiB
DISK=${DISK:-20}               # GiB, system disk
DATA_DISK=${DATA_DISK:-0}      # GiB, 0 for none; see README.md, "The data disk"
POOL=${POOL:-}                 # Proxmox pool, e.g. for a CSI token's scope
MAC=${MAC:-}                   # fixed MAC, e.g. for a DHCP reservation or inventory; empty lets Proxmox pick
TAGS=${TAGS:-talos}

net="virtio${MAC:+=$MAC},bridge=vmbr0"
ssh "$PROXMOX" bash -s <<SH
set -euo pipefail
qm create $VMID ${POOL:+--pool $POOL} --name $NAME --ostype l26 --machine q35 --bios ovmf \
  --efidisk0 $STORAGE:1,efitype=4m,pre-enrolled-keys=0 --cpu host --cores $CORES --memory $MEMORY --balloon 0 \
  --scsihw virtio-scsi-single \
  --scsi0 $STORAGE:0,import-from=$IMAGE,discard=on,ssd=1,iothread=1,cache=none --boot order=scsi0 \
  --net0 $net --ide2 $STORAGE:cloudinit \
  --ipconfig0 ip=$NET_PREFIX.$VMID/24,gw=$GATEWAY --nameserver $DNS --searchdomain $SEARCH \
  --agent enabled=1 --serial0 socket --vga std --onboot 0 --tags "$TAGS" >/dev/null
qm resize $VMID scsi0 ${DISK}G
if [ "$DATA_DISK" != 0 ]; then
  qm set $VMID --scsi1 $STORAGE:$DATA_DISK,cache=none,discard=on,iothread=1,ssd=1,wwn=0x5000c0de00000001 >/dev/null
fi
qm start $VMID
SH
echo "$NAME (VM $VMID) started at $NET_PREFIX.$VMID"

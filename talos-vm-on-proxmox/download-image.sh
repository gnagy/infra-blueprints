#!/bin/bash
# Has Proxmox download a Talos nocloud qcow2 from the Image Factory into its import storage, where VMs can use it
# with import-from. Prints the volume name.
#   SCHEMATIC_ID=<id> TALOS_VERSION=v1.14.7 ./download-image.sh
set -euo pipefail
: "${SCHEMATIC_ID:?set SCHEMATIC_ID (curl -s -X POST --data-binary @schematic.yaml https://factory.talos.dev/schematics)}"
: "${TALOS_VERSION:?set TALOS_VERSION, e.g. v1.14.7}"
PROXMOX=${PROXMOX:-root@192.168.1.10}
PROXMOX_NODE=${PROXMOX_NODE:-pve1}
IMPORT_STORAGE=${IMPORT_STORAGE:-local}
file="talos-${TALOS_VERSION#v}-${SCHEMATIC_ID:0:8}-nocloud-amd64.qcow2"
url="https://factory.talos.dev/image/${SCHEMATIC_ID}/${TALOS_VERSION}/nocloud-amd64.qcow2"
ssh "$PROXMOX" "pvesh create /nodes/${PROXMOX_NODE}/storage/${IMPORT_STORAGE}/download-url --content import --filename ${file} --url ${url}" >/dev/null
echo "${IMPORT_STORAGE}:import/${file}"

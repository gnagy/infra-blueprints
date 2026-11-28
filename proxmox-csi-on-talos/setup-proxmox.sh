#!/bin/bash
# Proxmox side of the CSI plugin for one cluster: the role (once per Proxmox cluster), a pool holding the cluster's
# VMs and the storage, a user with a privilege-separated token, and the role on the pool for both. Then the
# plugin's config, with the token, straight into the cluster as the Secret proxmox-csi-config; it is never printed.
#   CLUSTER=k1 VMIDS="120" CONTROLLER_VMID=9120 KUBECONFIG=… ./setup-proxmox.sh
set -euo pipefail
: "${CLUSTER:?}" "${VMIDS:?space-separated VM IDs of the nodes}" "${CONTROLLER_VMID:?a VM ID no VM uses, per cluster}"
PROXMOX=${PROXMOX:-root@192.168.1.10}
PROXMOX_URL=${PROXMOX_URL:-https://192.168.1.10:8006/api2/json}
STORAGE=${STORAGE:-local-zfs}
REGION=${REGION:-pve}
pool=k8s-$CLUSTER user=kubernetes-csi-$CLUSTER@pve

ssh "$PROXMOX" bash -s <<SH
set -euo pipefail
pveum role list --output-format json | grep -q '"roleid":"CSI"' ||
  pveum role add CSI --privs "VM.Audit VM.Config.Disk Datastore.Allocate Datastore.AllocateSpace Datastore.Audit"
pveum pool list --output-format json | grep -q '"poolid":"$pool"' || pveum pool add $pool
pveum pool modify $pool --vms "$(echo $VMIDS | tr ' ' ',')" --storage $STORAGE
pveum user list --output-format json | grep -q '"userid":"$user"' || pveum user add $user
pveum acl modify /pool/$pool --users $user --roles CSI
SH

kubectl create namespace csi-proxmox --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl label ns csi-proxmox pod-security.kubernetes.io/enforce=privileged --overwrite >/dev/null
# A new token each run: the old one is removed first.
ssh "$PROXMOX" "pveum user token remove $user csi >/dev/null 2>&1; pveum user token add $user csi --privsep 1 --output-format json" |
  python3 -c '
import json, sys
t = json.load(sys.stdin)
print("features:\n  controllerVmID: %s\nclusters:\n  - url: %s\n    insecure: true\n    token_id: \"%s\"\n    token_secret: \"%s\"\n    region: %s"
      % (sys.argv[1], sys.argv[2], t["full-tokenid"], t["value"], sys.argv[3]))' "$CONTROLLER_VMID" "$PROXMOX_URL" "$REGION" |
  kubectl -n csi-proxmox create secret generic proxmox-csi-config --from-file=config.yaml=/dev/stdin \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null
ssh "$PROXMOX" "pveum acl modify /pool/$pool --tokens '$user!csi' --roles CSI"
echo "pool $pool, token $user!csi, Secret csi-proxmox/proxmox-csi-config"

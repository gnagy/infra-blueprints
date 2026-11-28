#!/bin/bash
# Upgrades one tenant worker in place: drains it, moves its kubelet and/or Talos to the given versions, waits for it
# to be Ready on them, and lets work back on. Upgrade the TenantControlPlane's kubernetes.version first.
# Also updates the worker's rendered config (worker-<host>.yaml) and worker-patch.yaml, so a rebuilt worker matches.
#   ./upgrade-worker.sh <host> [--kubelet v1.37.3] [--talos v1.14.7]
set -euo pipefail
cd "$(dirname "$0")"
. ./tenant.env
export KUBECONFIG=$PWD/kubeconfig TALOSCONFIG=$PWD/talosconfig
node=${1:?usage: upgrade-worker.sh <host> [--kubelet vX] [--talos vX]}
shift
ip=""
for w in $WORKERS; do [ "${w%%=*}" = "$node" ] && ip=${w#*=}; done
[ -n "$ip" ] || { echo "$node is not in WORKERS (tenant.env)" >&2; exit 1; }
kubelet="" talos=""
while [ $# -gt 0 ]; do
  case $1 in
    --kubelet) kubelet=$2; shift 2 ;;
    --talos) talos=$2; shift 2 ;;
    *) echo "unknown option $1" >&2; exit 1 ;;
  esac
done
[ -n "$kubelet$talos" ] || { echo "nothing to upgrade: give --kubelet and/or --talos" >&2; exit 1; }
t() { talosctl -n "$ip" -e "$ip" "$@"; }
log() { echo "$(date +%T) $node: $*"; }
sedi() { if sed --version >/dev/null 2>&1; then sed -i "$@"; else sed -i '' "$@"; fi; }

log "drain"
kubectl drain "$node" --ignore-daemonsets --delete-emptydir-data --timeout=5m >/dev/null

if [ -n "$kubelet" ]; then
  log "kubelet $kubelet"
  t patch mc --mode no-reboot --patch "$(printf 'apiVersion: v1alpha1\nkind: KubeletConfig\nimage: ghcr.io/siderolabs/kubelet:%s\n' "$kubelet")" >/dev/null 2>&1
  [ -f "worker-$node.yaml" ] && sedi "s|image: ghcr.io/siderolabs/kubelet:v[0-9.]*|image: ghcr.io/siderolabs/kubelet:$kubelet|" "worker-$node.yaml"
fi

if [ -n "$talos" ]; then
  installer=$(sed -n 's|^ *image: \(factory.talos.dev/[a-z-]*installer/[^:]*\):v.*|\1|p' worker-patch.yaml)
  log "Talos $talos ($installer:$talos)"
  # Drained above. talosctl's own drain needs a kubeconfig from the Talos API, which only control planes serve.
  t upgrade --image "$installer:$talos" --drain=false --wait --timeout 10m >/dev/null 2>&1
  sedi "s|\(image: factory.talos.dev/[a-z-]*installer/[^:]*\):v[0-9.]*|\1:$talos|" worker-patch.yaml
  [ -f "worker-$node.yaml" ] && sedi "s|\(image: factory.talos.dev/[a-z-]*installer/[^:]*\):v[0-9.]*|\1:$talos|" "worker-$node.yaml"
fi

log "waiting for Ready on the new versions"
until [ "$(kubectl get node "$node" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ] &&
  { [ -z "$kubelet" ] || [ "$(kubectl get node "$node" -o jsonpath='{.status.nodeInfo.kubeletVersion}')" = "$kubelet" ]; } &&
  { [ -z "$talos" ] || kubectl get node "$node" -o jsonpath='{.status.nodeInfo.osImage}' | grep -q "(${talos})"; }; do
  sleep 3
done
kubectl uncordon "$node" >/dev/null
log "done: $(kubectl get node "$node" -o jsonpath='{.status.nodeInfo.osImage} {.status.nodeInfo.kubeletVersion}')"

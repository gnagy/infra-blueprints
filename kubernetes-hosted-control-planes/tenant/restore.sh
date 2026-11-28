#!/bin/bash
# Restores one tenant from backup.sh's output onto a management cluster that has Kamaji but not this tenant:
# the Secrets first (so the etcd chart and Kamaji reuse the old CAs), an empty etcd, the snapshot restored into each
# member's volume, the TenantControlPlane, and finally the workers' kubelets and the tenant's system pods.
#   ./restore.sh <dir>
# The workers keep running throughout; their apps keep serving while the tenant's API is away.
set -euo pipefail
in=${1:?usage: restore.sh <dir>}
in=$(cd "$in" && pwd)
cd "$(dirname "$0")"
. ./tenant.env
export KUBECONFIG=$MGMT_KUBECONFIG
ns=$TENANT etcd=etcd-$TENANT members=$ETCD_MEMBERS
peers=""
for i in $(seq 0 $((members - 1))); do
  peers+="${peers:+,}$etcd-$i=https://$etcd-$i.$etcd.$ns.svc.cluster.local:2380"
done

# Without a pinned dataStoreSchema the new object's UID becomes the key prefix, and the restored data is not found.
jq -e '.spec.dataStoreSchema' "$in/tenantcontrolplane.json" >/dev/null ||
  { echo "the backed-up TenantControlPlane has no dataStoreSchema: set it to the old prefix first" >&2; exit 1; }

kubectl create namespace "$ns" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
# Kamaji makes the datastore user's config and certificate again for the pinned schema.
jq --arg t "$TENANT" '.items |= map(select(.metadata.name != ($t + "-datastore-config") and .metadata.name != ($t + "-datastore-certificate")))' \
  "$in/secrets.json" | kubectl apply -f - >/dev/null

echo "== $etcd, empty"
helm upgrade --install "$etcd" clastix/kamaji-etcd --version 0.18.1 -n "$ns" -f etcd-values.yaml \
  --set fullnameOverride="$etcd" --set datastore.name="$TENANT" --wait --timeout 5m >/dev/null
kubectl -n "$ns" scale sts "$etcd" --replicas=0 >/dev/null
kubectl -n "$ns" wait pod -l app.kubernetes.io/instance="$etcd" --for=delete --timeout=120s >/dev/null 2>&1 || true

echo "== snapshot into each member's volume"
# One pod per member, so each runs on the node that holds its volume (local-path volumes are bound to a node).
for i in $(seq 0 $((members - 1))); do
  kubectl -n "$ns" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: etcd-restore-$i
spec:
  restartPolicy: Never
  initContainers:
    - name: wait-for-snapshot
      image: busybox:1.37.0
      command: [ sh, -c, 'until [ -f /restore/ready ]; do sleep 1; done' ]
      volumeMounts: [ { name: restore, mountPath: /restore } ]
    - name: restore
      image: quay.io/coreos/etcd:v3.6.12
      command:
        - etcdutl
        - snapshot
        - restore
        - /restore/snapshot.db
        - --name=$etcd-$i
        - --initial-cluster=$peers
        - --initial-cluster-token=kamaji
        - --initial-advertise-peer-urls=https://$etcd-$i.$etcd.$ns.svc.cluster.local:2380
        - --data-dir=/restore/member
      volumeMounts: [ { name: restore, mountPath: /restore } ]
  containers:
    - name: swap
      image: busybox:1.37.0
      command: [ sh, -c, 'set -e; rm -rf /data/member && mv /restore/member/member /data/member' ]
      volumeMounts:
        - { name: restore, mountPath: /restore }
        - { name: data, mountPath: /data }
  volumes:
    - { name: restore, emptyDir: { } }
    - { name: data, persistentVolumeClaim: { claimName: data-$etcd-$i } }
YAML
done
for i in $(seq 0 $((members - 1))); do
  kubectl -n "$ns" wait pod/etcd-restore-$i --for=jsonpath='{.status.initContainerStatuses[0].state.running}' \
    --timeout=180s >/dev/null
  kubectl -n "$ns" cp -c wait-for-snapshot "$in/snapshot.db" etcd-restore-$i:/restore/snapshot.db >/dev/null
  kubectl -n "$ns" exec etcd-restore-$i -c wait-for-snapshot -- touch /restore/ready
done
for i in $(seq 0 $((members - 1))); do
  kubectl -n "$ns" wait pod/etcd-restore-$i --for=jsonpath='{.status.phase}'=Succeeded --timeout=180s >/dev/null
  kubectl -n "$ns" delete pod etcd-restore-$i >/dev/null
done

echo "== $etcd from the snapshot"
kubectl -n "$ns" scale sts "$etcd" --replicas="$members" >/dev/null
kubectl -n "$ns" rollout status sts "$etcd" --timeout=300s >/dev/null

echo "== TenantControlPlane"
kubectl apply -f "$in/tenantcontrolplane.json" >/dev/null
kubectl -n "$ns" wait tcp "$TENANT" --for=jsonpath='{.status.kubernetesResources.version.status}'=Ready --timeout=300s

# Restoring rolled etcd's revision back. The kubelets' watches are past it, so they never see new pods until
# restarted, and service account tokens issued after the snapshot are rejected. So: restart the kubelets (their pods
# keep running), then the tenant's system workloads for fresh tokens. App pods that use no token are left alone.
echo "== kubelets and system pods"
for w in $WORKERS; do
  ip=${w#*=}
  talosctl --talosconfig talosconfig -n "$ip" -e "$ip" service kubelet restart >/dev/null
done
export KUBECONFIG=$PWD/kubeconfig
for n in kube-system ${SYSTEM_NAMESPACES:-}; do
  kubectl -n "$n" rollout restart deploy,ds >/dev/null 2>&1 || true
  kubectl -n "$n" rollout status deploy,ds --timeout=300s >/dev/null 2>&1 || echo "$n is still rolling out"
done
kubectl get pods -A | grep -vE 'Running|Completed' || echo "all pods running"

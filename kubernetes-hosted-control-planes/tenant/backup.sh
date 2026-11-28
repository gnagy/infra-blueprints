#!/bin/bash
# Backs up one tenant from the management cluster: a snapshot of its etcd, the Secrets in its namespace (its CAs,
# certificates, and the etcd's own certificates) and the TenantControlPlane. The output holds private keys.
#   ./backup.sh <dir>
set -euo pipefail
out=${1:?usage: backup.sh <dir>}
mkdir -p "$out" && chmod 700 "$out" && out=$(cd "$out" && pwd)
cd "$(dirname "$0")"
. ./tenant.env
export KUBECONFIG=$MGMT_KUBECONFIG
ns=$TENANT etcd=etcd-$TENANT

kubectl -n "$ns" delete pod etcd-backup --ignore-not-found --wait >/dev/null
kubectl -n "$ns" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: etcd-backup
spec:
  restartPolicy: Never
  initContainers:
    - name: snapshot
      image: quay.io/coreos/etcd:v3.6.12
      command:
        - etcdctl
        - --endpoints=https://$etcd-client.$ns.svc.cluster.local:2379
        - --cacert=/pki/ca.crt
        - --cert=/pki/tls.crt
        - --key=/pki/tls.key
        - snapshot
        - save
        - /backup/snapshot.db
      volumeMounts:
        - { name: pki, mountPath: /pki }
        - { name: backup, mountPath: /backup }
  containers:
    - name: hold
      image: busybox:1.37.0
      command: [ sleep, "600" ]
      volumeMounts:
        - { name: backup, mountPath: /backup }
  volumes:
    - name: pki
      projected:
        sources:
          - secret: { name: $etcd-certs, items: [ { key: ca.crt, path: ca.crt } ] }
          - secret: { name: $etcd-root-client-certs }
    - { name: backup, emptyDir: { } }
YAML
kubectl -n "$ns" wait pod/etcd-backup --for=condition=Ready --timeout=120s >/dev/null
kubectl -n "$ns" cp -c hold etcd-backup:/backup/snapshot.db "$out/snapshot.db" >/dev/null
kubectl -n "$ns" delete pod etcd-backup --wait=false >/dev/null

strip='del(.metadata.uid, .metadata.resourceVersion, .metadata.creationTimestamp, .metadata.generation,
             .metadata.managedFields, .metadata.ownerReferences, .metadata.finalizers, .status)'
kubectl -n "$ns" get secrets -o json |
  jq ".items |= map(select(.type != \"helm.sh/release.v1\") | $strip)" >"$out/secrets.json"
kubectl -n "$ns" get tcp "$TENANT" -o json | jq "$strip" >"$out/tenantcontrolplane.json"
chmod 600 "$out"/*
ls -l "$out"

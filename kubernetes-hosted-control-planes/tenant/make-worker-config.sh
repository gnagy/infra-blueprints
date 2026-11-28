#!/bin/bash
# Renders one Talos worker config per worker in tenant.env: talosctl gen config for the tenant's endpoint with the
# workers' own Talos secrets (secrets.yaml, made once with `talosctl gen secrets`), the tenant's CA from the
# management cluster as the API server CA to trust, worker-patch.yaml, the building blocks' patches in patches/,
# and the worker's hostname. Writes worker-<host>.yaml (secrets inside: mode 600, keep out of git) and talosconfig.
#   ./make-worker-config.sh            (CA_FILE=<pem> to use a CA file instead of the management cluster's Secret)
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
cd "$here"
. ./tenant.env
[ -f secrets.yaml ] || { umask 077; talosctl gen secrets -o secrets.yaml; }
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT

if [ -n "${CA_FILE:-}" ]; then cp "$CA_FILE" "$tmp/ca.crt"; else
  KUBECONFIG=$MGMT_KUBECONFIG kubectl -n "$TENANT" get secret "$TENANT-ca" -o jsonpath='{.data.ca\.crt}' | base64 -d >"$tmp/ca.crt"
fi
{ echo "apiVersion: v1alpha1"; echo "kind: KubeAPIServerCAConfig"; echo "acceptedCAs:"; echo "  - |"; sed 's/^/    /' "$tmp/ca.crt"; } >"$tmp/ca-patch.yaml"

patches=(--config-patch @worker-patch.yaml --config-patch @"$tmp/ca-patch.yaml")
for p in patches/*.yaml; do [ -e "$p" ] && patches+=(--config-patch @"$p"); done

for w in $WORKERS; do
  host=${w%%=*}
  printf 'apiVersion: v1alpha1\nkind: HostnameConfig\nauto: "off"\nhostname: %s\n' "$host" >"$tmp/host.yaml"
  talosctl gen config "$TENANT" "https://$TENANT_IP:6443" --with-secrets secrets.yaml --output-types worker \
    "${patches[@]}" --config-patch @"$tmp/host.yaml" --output "worker-$host.yaml" --force >/dev/null
  chmod 600 "worker-$host.yaml"
  echo "worker-$host.yaml"
done
talosctl gen config "$TENANT" "https://$TENANT_IP:6443" --with-secrets secrets.yaml --output-types talosconfig \
  --output talosconfig --force >/dev/null && chmod 600 talosconfig

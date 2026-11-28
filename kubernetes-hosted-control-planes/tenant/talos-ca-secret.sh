#!/bin/bash
# Makes the Secret <tenant>-talos-ca on the management cluster for the talos-csr-signer sidecar, from the workers'
# Talos secrets bundle (secrets.yaml): the OS CA certificate and key, and the trustd token the workers present.
# The ED25519 key's PEM header is relabelled to PKCS#8's ("PRIVATE KEY"), same bytes, because cert-manager reads
# only that form. Needs Python 3 with PyYAML.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
cd "$here"
. ./tenant.env
python3 - secrets.yaml "$TENANT" <<'PY' | KUBECONFIG=$MGMT_KUBECONFIG kubectl apply -f - >/dev/null
import base64, json, sys, yaml
s = yaml.safe_load(open(sys.argv[1]))
key = base64.b64decode(s["certs"]["os"]["key"]).decode().replace("ED25519 PRIVATE KEY", "PRIVATE KEY")
data = {"tls.crt": s["certs"]["os"]["crt"], "tls.key": base64.b64encode(key.encode()).decode(),
        "token": base64.b64encode(s["trustdinfo"]["token"].encode()).decode()}
print(json.dumps({"apiVersion": "v1", "kind": "Secret", "type": "Opaque",
                  "metadata": {"name": sys.argv[2] + "-talos-ca", "namespace": sys.argv[2]}, "data": data}))
PY
echo "$TENANT-talos-ca applied"

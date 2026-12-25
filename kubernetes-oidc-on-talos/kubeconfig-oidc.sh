#!/bin/sh
# Writes a kubeconfig that signs in through the identity provider with kubelogin. It holds no secret: only the
# API server's address and CA certificate, taken from the admin kubeconfig, and how to get a token.
# Usage: CLUSTER=k1 ISSUER=https://auth.lab.example.com ISSUER_NAME=lab-authelia ./kubeconfig-oidc.sh <admin-kubeconfig> > kubeconfig.oidc
# The user and the context are both named <issuer name>@<cluster>, so files for several clusters merge without clashes.
set -eu
: "${CLUSTER:?}" "${ISSUER:?}" "${ISSUER_NAME:?}"
ADMIN=$1
SERVER=$(kubectl --kubeconfig "$ADMIN" config view --raw --minify -o jsonpath='{.clusters[0].cluster.server}')
CA=$(kubectl --kubeconfig "$ADMIN" config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}')
cat <<YAML
apiVersion: v1
kind: Config
clusters:
  - name: $CLUSTER
    cluster:
      server: $SERVER
      certificate-authority-data: $CA
users:
  - name: $ISSUER_NAME@$CLUSTER
    user:
      exec:
        apiVersion: client.authentication.k8s.io/v1
        command: kubelogin
        args:
          - get-token
          - --oidc-issuer-url=$ISSUER
          - --oidc-client-id=k8s-$CLUSTER-kubectl
          - --oidc-pkce-method=S256
          - --oidc-extra-scope=email
          - --oidc-extra-scope=profile
          - --oidc-extra-scope=groups
        interactiveMode: IfAvailable
contexts:
  - name: $ISSUER_NAME@$CLUSTER
    context: { cluster: $CLUSTER, user: $ISSUER_NAME@$CLUSTER }
current-context: $ISSUER_NAME@$CLUSTER
YAML

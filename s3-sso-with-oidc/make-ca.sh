#!/bin/sh
# A dedicated CA for the gateway <-> IAM link, the IAM service's certificate, and one
# client certificate per gateway. Writes into ./pki (mode 600 keys); put the results
# into vault.yml and delete the keys from disk.
#
#   ./make-ca.sh ca                          the CA (10 years)
#   ./make-ca.sh server edge.lab.example.com 192.168.1.5
#   ./make-ca.sh gateway nas                 a gateway's client certificate (3 years)
set -eu
umask 077
mkdir -p pki
cd pki

leaf() { # name cn eku san
  openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
    -keyout "$1.key" -out "$1.csr" -subj "/CN=$2" 2>/dev/null
  printf 'basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=%s\n%s\n' \
    "$3" "$4" > "$1.ext"
  openssl x509 -req -in "$1.csr" -CA ca.crt -CAkey ca.key -CAcreateserial \
    -out "$1.crt" -days 1095 -extfile "$1.ext" 2>/dev/null
  rm -f "$1.csr" "$1.ext"
  openssl verify -CAfile ca.crt "$1.crt"
}

case "${1:-}" in
  ca)
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
      -keyout ca.key -out ca.crt -days 3650 -subj "/CN=versitygw IAM private CA" \
      -addext "basicConstraints=critical,CA:TRUE,pathlen:0" \
      -addext "keyUsage=critical,keyCertSign,cRLSign" 2>/dev/null
    echo "pki/ca.crt, pki/ca.key" ;;
  server)
    leaf iam-server "$2" serverAuth "subjectAltName=DNS:$2,IP:$3" ;;
  gateway)
    leaf "gateway-$2" "versitygw-$2" clientAuth "" ;;
  *)
    echo "usage: $0 ca | server <dns> <ip> | gateway <name>" >&2; exit 2 ;;
esac

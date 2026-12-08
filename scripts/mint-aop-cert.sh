#!/usr/bin/env bash
# Mint the post-quantum CA and client certificate that Cloudflare presents to
# Traefik. Run it once, and again when the leaf expires. Nothing here touches the
# repository; you copy the three outputs where they belong.
set -euo pipefail

OUT="./aop-certs"
ROTATE=0
CA_DAYS=1826
LEAF_DAYS=365
ALG="ML-DSA-44"

usage() {
  cat <<EOF
Mint an $ALG CA and the Authenticated Origin Pulls client certificate.

Usage: $(basename "$0") [--out DIR] [--rotate] [--help]

  --out DIR   where the files are written (default $OUT)
  --rotate    replace an existing CA or leaf instead of reusing it

Outputs:
  ca.crt      public CA certificate, commit to ansible/roles/traefik/files/aop-ca.crt
  ca.key      CA private key, move to the password manager and delete here
  leaf.crt    client certificate Cloudflare presents
  leaf.key    client certificate private key, goes into iac/secrets.sops.yaml
  secrets.snippet.yaml  the two SOPS keys ready to paste; mode 0600

Afterwards:
  1. Copy ca.crt over ansible/roles/traefik/files/aop-ca.crt and deploy Traefik.
  2. Paste secrets.snippet.yaml into iac/secrets.sops.yaml with 'sops iac/secrets.sops.yaml'.
  3. Apply the cloudflare root; Terraform uploads leaf.crt and leaf.key.
  4. Move ca.key into the password manager, then delete it and the snippet.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --out) OUT="$2"; shift 2 ;;
    --rotate) ROTATE=1; shift ;;
    --help|-h) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

command -v openssl >/dev/null || { echo "openssl not found" >&2; exit 1; }
if ! openssl list -signature-algorithms 2>/dev/null | grep -q "$ALG"; then
  echo "this openssl cannot do $ALG; 3.5 or later is required ($(openssl version))" >&2
  exit 1
fi

umask 077
mkdir -p "$OUT"

gen_key() {
  openssl genpkey -algorithm "$ALG" -out "$1" -provparam ml-dsa.output_formats=seed-only
}

if [ -f "$OUT/ca.key" ] && [ "$ROTATE" -eq 0 ]; then
  echo "reusing existing CA in $OUT (pass --rotate to replace it)"
else
  [ -f "$OUT/ca.key" ] && echo "rotating the CA: certificates already issued by it stop validating"
  gen_key "$OUT/ca.key"
  openssl req -x509 -new -key "$OUT/ca.key" -sha512 -days "$CA_DAYS" \
    -subj "/CN=homelab AOP CA $(date +%Y)" \
    -addext "basicConstraints=critical,CA:TRUE" \
    -out "$OUT/ca.crt"
  chmod 644 "$OUT/ca.crt"
  echo "wrote $OUT/ca.key and $OUT/ca.crt"
fi

if [ -f "$OUT/leaf.key" ] && [ "$ROTATE" -eq 0 ]; then
  echo "refusing to overwrite $OUT/leaf.key without --rotate" >&2
  exit 1
fi

gen_key "$OUT/leaf.key"
openssl req -new -key "$OUT/leaf.key" \
  -subj "/CN=cloudflare-aop.${AOP_DOMAIN:-lukapg.dev}" -out "$OUT/leaf.csr"
openssl x509 -req -in "$OUT/leaf.csr" \
  -CA "$OUT/ca.crt" -CAkey "$OUT/ca.key" -CAcreateserial \
  -days "$LEAF_DAYS" -sha512 \
  -extfile <(printf 'basicConstraints=CA:FALSE\nextendedKeyUsage=clientAuth\n') \
  -out "$OUT/leaf.crt"
rm -f "$OUT/leaf.csr"
chmod 644 "$OUT/leaf.crt"
rm -f "$OUT/ca.srl" 2>/dev/null || true
echo "wrote $OUT/leaf.key and $OUT/leaf.crt"

{
  echo "AOP_LEAF_CERT: |"
  sed 's/^/  /' "$OUT/leaf.crt"
  echo "AOP_LEAF_KEY: |"
  sed 's/^/  /' "$OUT/leaf.key"
} > "$OUT/secrets.snippet.yaml"
chmod 600 "$OUT/secrets.snippet.yaml"
echo "wrote $OUT/secrets.snippet.yaml"

openssl x509 -in "$OUT/leaf.crt" -noout -subject -issuer -dates
openssl x509 -in "$OUT/leaf.crt" -noout -text | grep -m1 "Signature Algorithm"
echo
echo "The CA private key is $OUT/ca.key. Move it to the password manager, then delete it."

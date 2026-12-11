#!/usr/bin/env bash
set -euo pipefail

IDENTITY="Sopro Developer"
KEYCHAIN="${HOME}/Library/Keychains/login.keychain-db"
OPENSSL="/usr/bin/openssl"

if security find-identity -v -p codesigning | grep -q "$IDENTITY"; then
  echo "Identity already exists: $IDENTITY"
  security find-identity -v -p codesigning | grep "$IDENTITY"
  exit 0
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

cat > "$TMP/openssl.cnf" <<'EOF'
[req]
distinguished_name = dn
req_extensions = v3_req
prompt = no

[dn]
CN = Sopro Developer
O = Sopro
C = BR

[v3_req]
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
EOF

"$OPENSSL" req -x509 -newkey rsa:2048 -days 3650 -nodes \
  -keyout "$TMP/key.pem" -out "$TMP/cert.pem" \
  -config "$TMP/openssl.cnf" -extensions v3_req

"$OPENSSL" pkcs12 -export \
  -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
  -out "$TMP/cert.p12" -passout pass:sopro \
  -name "$IDENTITY"

security import "$TMP/cert.p12" \
  -k "$KEYCHAIN" -P sopro \
  -T /usr/bin/codesign -T /usr/bin/security

security add-trusted-cert -d -r trustRoot -p codeSign -k "$KEYCHAIN" "$TMP/cert.pem"
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "" "$KEYCHAIN" 2>/dev/null || true

echo "Created identity:"
security find-identity -v -p codesigning | grep "$IDENTITY"

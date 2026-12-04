#!/usr/bin/env bash
set -euo pipefail

CERT_NAME="${1:-KokoroReader Local Dev}"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

if security find-identity -p codesigning "$KEYCHAIN" | grep -q "\"$CERT_NAME\""; then
  echo "✅ Certificate \"$CERT_NAME\" already exists in login keychain."
  security find-identity -p codesigning "$KEYCHAIN" | grep "\"$CERT_NAME\"" || true
  exit 0
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

cat > "$TMP_DIR/cert.cnf" <<EOF
[ req ]
default_bits       = 2048
distinguished_name = req_dn
x509_extensions    = codesign_ext
prompt             = no

[ req_dn ]
CN = $CERT_NAME

[ codesign_ext ]
basicConstraints       = critical, CA:false
keyUsage               = critical, digitalSignature
extendedKeyUsage       = critical, codeSigning
subjectKeyIdentifier   = hash
EOF

echo "🔐 Generating 10-year self-signed code signing certificate \"$CERT_NAME\"..."
openssl req -x509 -newkey rsa:2048 -nodes \
  -keyout "$TMP_DIR/key.pem" \
  -out "$TMP_DIR/cert.pem" \
  -days 3650 \
  -config "$TMP_DIR/cert.cnf" \
  2>/dev/null

# Use -legacy on OpenSSL 3.x so macOS Keychain can import the PKCS#12 bundle
P12_PASS="kokoro-local-import"
if openssl pkcs12 -help 2>&1 | grep -q -- "-legacy"; then
  openssl pkcs12 -export -legacy \
    -inkey "$TMP_DIR/key.pem" \
    -in "$TMP_DIR/cert.pem" \
    -out "$TMP_DIR/cert.p12" \
    -passout "pass:$P12_PASS"
else
  openssl pkcs12 -export \
    -inkey "$TMP_DIR/key.pem" \
    -in "$TMP_DIR/cert.pem" \
    -out "$TMP_DIR/cert.p12" \
    -passout "pass:$P12_PASS"
fi

echo "📥 Importing certificate & private key into login keychain..."
security import "$TMP_DIR/cert.p12" \
  -k "$KEYCHAIN" \
  -P "$P12_PASS" \
  -T /usr/bin/codesign \
  -T /usr/bin/security

echo "🛡️  Setting Code Signing trust (macOS may prompt for Touch ID / password once)..."
if security add-trusted-cert -r trustRoot -p codeSign -k "$KEYCHAIN" "$TMP_DIR/cert.pem"; then
  echo "✅ Certificate \"$CERT_NAME\" installed and trusted for code signing!"
else
  echo "⚠️  Certificate imported, but trust setting was not completed non-interactively."
  echo "   To finish trusting it: open Keychain Access -> login -> \"$CERT_NAME\" -> Trust -> Code Signing: Always Trust."
fi

security find-identity -p codesigning "$KEYCHAIN" || true

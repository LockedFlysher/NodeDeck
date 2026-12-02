#!/bin/zsh
# Create a persistent 10-year local Code Signing certificate ("NodeDeck Local Signing")
# in the user's macOS login keychain so macOS TCC (Screen Recording, Accessibility,
# Input Monitoring, Local Network) & Keychain permissions NEVER reset on app rebuild/upgrade.
set -euo pipefail

CERT_NAME="${1:-NodeDeck Local Signing}"
LOGIN_KC="$HOME/Library/Keychains/login.keychain-db"

if security find-identity -v -p codesigning "$LOGIN_KC" 2>/dev/null | grep -Fq "\"$CERT_NAME\""; then
    echo "==> Code signing identity \"$CERT_NAME\" already exists and is valid:"
    security find-identity -v -p codesigning "$LOGIN_KC" | grep -F "\"$CERT_NAME\""
    exit 0
fi

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

cat > "$WORK_DIR/cert.cnf" << EOF
[ req ]
default_bits       = 2048
distinguished_name = req_dn
x509_extensions    = codesign_ext
prompt             = no

[ req_dn ]
CN = $CERT_NAME
O  = NodeDeck

[ codesign_ext ]
basicConstraints       = critical,CA:false
keyUsage               = critical,digitalSignature
extendedKeyUsage       = critical,codeSigning
subjectKeyIdentifier   = hash
EOF

echo "==> Generating 10-year RSA-2048 Code Signing certificate: $CERT_NAME"
openssl req -x509 -newkey rsa:2048 -nodes \
    -keyout "$WORK_DIR/key.pem" \
    -out "$WORK_DIR/cert.pem" \
    -days 3650 \
    -config "$WORK_DIR/cert.cnf" 2>/dev/null

# Use -legacy if OpenSSL 3.x so macOS Keychain `security import` parses PKCS#12 cleanly
P12_PASS="nodedeck-local-sign-tmp"
if openssl pkcs12 -help 2>&1 | grep -q -- "-legacy"; then
    openssl pkcs12 -export -legacy \
        -inkey "$WORK_DIR/key.pem" \
        -in "$WORK_DIR/cert.pem" \
        -out "$WORK_DIR/ident.p12" \
        -passout "pass:$P12_PASS"
else
    openssl pkcs12 -export \
        -inkey "$WORK_DIR/key.pem" \
        -in "$WORK_DIR/cert.pem" \
        -out "$WORK_DIR/ident.p12" \
        -passout "pass:$P12_PASS"
fi

echo "==> Importing private key & certificate into $LOGIN_KC..."
security import "$WORK_DIR/ident.p12" \
    -k "$LOGIN_KC" \
    -P "$P12_PASS" \
    -T /usr/bin/codesign \
    -T /usr/bin/security

echo "==> Marking certificate trusted for Code Signing (macOS may prompt Touch ID / password once)..."
security add-trusted-cert -r trustRoot -p codeSign -k "$LOGIN_KC" "$WORK_DIR/cert.pem"

echo "==> Verifying valid code signing identities:"
security find-identity -v -p codesigning "$LOGIN_KC" | grep -F "\"$CERT_NAME\"" || {
    echo "WARNING: Identity imported, but trust not yet confirmed. Open Keychain Access -> '$CERT_NAME' -> Trust -> Code Signing -> Always Trust."
    exit 1
}
echo "==> Done! Future NodeDeck macOS builds will automatically sign with \"$CERT_NAME\" and preserve all TCC permissions."

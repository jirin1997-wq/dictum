#!/bin/bash
# One-time setup, run by the owner of this Mac: creates a self-signed code-signing certificate
# "Dictum Dev" in the login keychain. make-app.sh then signs every build with it, so macOS keeps
# the granted permissions (Accessibility, Screen Recording, Microphone) across rebuilds.
set -euo pipefail

NAME="Dictum Dev"
if security find-identity -p codesigning | grep -q "\"$NAME\""; then
    echo "Certificate \"$NAME\" already exists."
    exit 0
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

cat > "$TMP/cert.conf" <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $NAME
[ext]
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
basicConstraints = critical, CA:false
EOF

openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
    -keyout "$TMP/key.pem" -out "$TMP/cert.pem" -config "$TMP/cert.conf" 2>/dev/null
openssl pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
    -out "$TMP/dictum.p12" -name "$NAME" -passout pass:dictum
security import "$TMP/dictum.p12" -k "$HOME/Library/Keychains/login.keychain-db" \
    -P dictum -T /usr/bin/codesign

echo "Created:"
security find-identity -p codesigning | grep "$NAME"

#!/bin/zsh
# One-time: creates a self-signed code signing certificate in its own keychain, so every build
# of Recorder has the same signing identity and macOS keeps its Microphone / System Audio permissions.
# (Ad-hoc signatures are tied to the exact binary, so each rebuild looked like a new app.)
set -euo pipefail

DIR="$HOME/Library/Application Support/Recorder/Signing"
KEYCHAIN="$DIR/recorder-signing.keychain-db"
IDENTITY="Recorder Local Signing"

if [[ -f "$KEYCHAIN" ]]; then
  echo "Signing keychain already exists: $KEYCHAIN"
  exit 0
fi

mkdir -p "$DIR"
chmod 700 "$DIR"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# Random password for the dedicated keychain; build-app.sh reads it to unlock the keychain.
openssl rand -hex 24 > "$DIR/keychain-password"
chmod 600 "$DIR/keychain-password"
PASSWORD="$(cat "$DIR/keychain-password")"

cat > "$TMP/cert.cnf" <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $IDENTITY
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
EOF
openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$TMP/cert.cnf" \
  -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>/dev/null

security create-keychain -p "$PASSWORD" "$KEYCHAIN"
security set-keychain-settings "$KEYCHAIN"  # no auto-lock timeout
security unlock-keychain -p "$PASSWORD" "$KEYCHAIN"
security import "$TMP/key.pem" -k "$KEYCHAIN" -t priv -T /usr/bin/codesign
security import "$TMP/cert.pem" -k "$KEYCHAIN" -t cert
# Let codesign use the key without a GUI prompt.
security set-key-partition-list -S apple-tool:,apple: -s -k "$PASSWORD" "$KEYCHAIN" >/dev/null

echo "Created signing identity \"$IDENTITY\" in $KEYCHAIN"

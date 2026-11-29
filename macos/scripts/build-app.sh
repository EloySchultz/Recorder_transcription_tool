#!/bin/zsh
# Builds Recorder.app into ./build. Usage: scripts/build-app.sh [--install]
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release
BIN_DIR="$(swift build -c release --show-bin-path)"

APP="build/Recorder.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/Recorder" "$APP/Contents/MacOS/Recorder"
cp Resources/Info.plist "$APP/Contents/Info.plist"
# SwiftPM resource bundles from dependencies (looked up via Bundle.main.resourceURL).
for bundle in "$BIN_DIR"/*.bundle(N); do
  cp -R "$bundle" "$APP/Contents/Resources/"
done

# Sign with the stable identity from scripts/setup-signing.sh so macOS permissions survive rebuilds;
# fall back to ad-hoc signing (permissions reset on every build) if it hasn't been set up.
SIGNING_DIR="$HOME/Library/Application Support/Recorder/Signing"
KEYCHAIN="$SIGNING_DIR/recorder-signing.keychain-db"
if [[ -f "$KEYCHAIN" ]]; then
  security unlock-keychain -p "$(cat "$SIGNING_DIR/keychain-password")" "$KEYCHAIN"
  # By SHA-1: codesign won't match a self-signed (untrusted) identity by name.
  IDENTITY_HASH="$(security find-identity -p codesigning "$KEYCHAIN" | awk '/Recorder Local Signing/ { print $2; exit }')"
  # codesign only finds identities in the user's keychain search list, so add ours just for signing.
  ORIGINAL_KEYCHAINS=("${(@f)$(security list-keychains -d user | sed -e 's/^ *"//' -e 's/"$//')}")
  trap 'security list-keychains -d user -s "${ORIGINAL_KEYCHAINS[@]}"' EXIT
  security list-keychains -d user -s "${ORIGINAL_KEYCHAINS[@]}" "$KEYCHAIN"
  codesign --force --deep --sign "$IDENTITY_HASH" "$APP"
  security list-keychains -d user -s "${ORIGINAL_KEYCHAINS[@]}"
  trap - EXIT
else
  echo "warning: no stable signing identity; run scripts/setup-signing.sh to keep permissions across builds"
  codesign --force --deep --sign - "$APP"
fi
echo "Built $APP"

if [[ "${1:-}" == "--install" ]]; then
  # ~/Applications: /Applications is often not writable on managed Macs. Spotlight indexes both.
  mkdir -p ~/Applications
  rm -rf ~/Applications/Recorder.app
  cp -R "$APP" ~/Applications/
  echo "Installed ~/Applications/Recorder.app"
fi

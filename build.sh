#!/bin/bash
# Builds ScreenGrab.app.   Usage:  ./build.sh          (build only)
#                                  ./build.sh install  (build + copy to ~/Applications and launch)
set -euo pipefail
cd "$(dirname "$0")"

if ! command -v swiftc >/dev/null 2>&1; then
  echo "Swift compiler not found. Run:  xcode-select --install   then try again."
  exit 1
fi

APP="build/ScreenGrab.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Info.plist "$APP/Contents/Info.plist"

# App icon: icon.png (1024×1024) → AppIcon.icns, using macOS's built-in sips + iconutil
if [[ -f icon.png ]]; then
  ICONSET="build/AppIcon.iconset"
  rm -rf "$ICONSET"; mkdir -p "$ICONSET"
  for s in 16 32 128 256 512; do
    sips -z $s $s icon.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
    sips -z $((s*2)) $((s*2)) icon.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
fi

echo "Compiling…"
swiftc -O -swift-version 5 -parse-as-library \
  -target "$(uname -m)-apple-macos14.0" \
  -framework AppKit -framework ScreenCaptureKit -framework Carbon -framework ServiceManagement \
  -o "$APP/Contents/MacOS/ScreenGrab" Sources/ScreenGrab.swift

# Sign with a stable local identity so macOS keeps the Screen Recording permission across rebuilds.
# (An ad-hoc signature changes on every build, which makes macOS treat each build as a new app.)
IDENTITY="ScreenGrab Local Signer"
NEW_IDENTITY=0
if ! security find-certificate -c "$IDENTITY" >/dev/null 2>&1; then
  echo "Creating a local code-signing certificate (one time only)…"
  TMP="$(mktemp -d)"
  cat > "$TMP/cfg" <<CFG
[req]
distinguished_name = dn
prompt = no
[dn]
CN = $IDENTITY
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CFG
  /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$TMP/cfg" -extensions ext \
    -keyout "$TMP/key.pem" -out "$TMP/cert.pem" >/dev/null 2>&1
  /usr/bin/openssl pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -name "$IDENTITY" \
    -out "$TMP/id.p12" -passout pass:screengrab >/dev/null 2>&1
  security import "$TMP/id.p12" -k "$HOME/Library/Keychains/login.keychain-db" -P screengrab \
    -T /usr/bin/codesign >/dev/null
  rm -rf "$TMP"
  NEW_IDENTITY=1
fi

if codesign --force --sign "$IDENTITY" "$APP" 2>/dev/null; then
  echo "Signed with \"$IDENTITY\""
else
  echo "Couldn't use the local certificate — falling back to ad-hoc signing."
  codesign --force --sign - "$APP"
fi
echo "Built $APP"

if [[ "${1:-}" == "install" ]]; then
  mkdir -p "$HOME/Applications"
  pkill -x ScreenGrab 2>/dev/null || true
  # If the copy being replaced was ad-hoc signed, its old Screen Recording permission won't apply to the
  # newly signed app, so clear it and let macOS ask again.
  if [[ -d "$HOME/Applications/ScreenGrab.app" ]] && \
     codesign -dv "$HOME/Applications/ScreenGrab.app" 2>&1 | grep -q "Signature=adhoc"; then
    NEW_IDENTITY=1
  fi
  if [[ "$NEW_IDENTITY" == 1 ]]; then
    # Clear the old (ad-hoc) permission entry so macOS asks once more for the newly signed app.
    tccutil reset ScreenCapture local.screengrab >/dev/null 2>&1 || true
    echo "macOS will ask for Screen Recording permission once more. Allow it, then reopen ScreenGrab."
  fi
  rm -rf "$HOME/Applications/ScreenGrab.app"
  cp -R "$APP" "$HOME/Applications/"
  touch "$HOME/Applications/ScreenGrab.app"   # nudge Finder/Dock to pick up the new icon
  open "$HOME/Applications/ScreenGrab.app"
  echo "Installed to ~/Applications and launched — look for the viewfinder icon in the menu bar."
fi

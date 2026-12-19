#!/bin/bash
# Builds ScreenGrab.app and packages it as a drag-to-install disk image.
#   Usage:  ./make_dmg.sh        → build/ScreenGrab-<version>.dmg
set -euo pipefail
cd "$(dirname "$0")"

bash build.sh
APP="build/ScreenGrab.app"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' Info.plist)"
DMG="build/ScreenGrab-$VERSION.dmg"
rm -f "$DMG"

# Retina-ready background (1x + 2x in one TIFF)
BG="build/dmg-background.tiff"
tiffutil -cathidpicheck dmg/background.png dmg/background@2x.png -out "$BG" >/dev/null 2>&1 || BG="dmg/background.png"

echo "Packaging…"
STYLED=0
if [[ ! -x build/.venv/bin/dmgbuild ]]; then
  echo "Installing the dmgbuild helper (one time only)…"
  rm -rf build/.venv
  if /usr/bin/python3 -m venv build/.venv >/dev/null 2>&1 || python3 -m venv build/.venv >/dev/null 2>&1; then
    build/.venv/bin/pip install --quiet --disable-pip-version-check dmgbuild >/dev/null 2>&1 || true
  fi
fi
if [[ -x build/.venv/bin/dmgbuild ]]; then
  if build/.venv/bin/dmgbuild -s dmg/settings.py \
       -D app="$APP" -D background="$BG" -D volicon="$APP/Contents/Resources/AppIcon.icns" \
       "ScreenGrab" "$DMG" >/dev/null; then
    STYLED=1
  fi
fi

if [[ "$STYLED" != 1 ]]; then
  echo "Styled packaging unavailable — making a plain disk image instead."
  STAGE="$(mktemp -d)"
  cp -R "$APP" "$STAGE/"
  ln -s /Applications "$STAGE/Applications"
  hdiutil create -volname "ScreenGrab" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
  rm -rf "$STAGE"
fi

# Sign the disk image with the same local identity as the app (harmless if unavailable)
codesign --force --sign "ScreenGrab Local Signer" "$DMG" >/dev/null 2>&1 || true

echo ""
echo "Done: $DMG"
open -R "$DMG"

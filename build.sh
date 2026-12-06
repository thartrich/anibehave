#!/bin/bash
# Builds "AniBehave.app" next to this script. Needs the Xcode Command Line Tools.
set -euo pipefail
cd "$(dirname "$0")"

if ! xcrun --find swiftc >/dev/null 2>&1; then
  echo "Swift isn't installed. Run:  xcode-select --install   then run this again."
  exit 1
fi

APP="AniBehave.app"
ARCH="$(uname -m)"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

echo "Compiling…"
xcrun --sdk macosx swiftc -O -swift-version 5 \
  -target "${ARCH}-apple-macos14.0" \
  -framework AppKit -framework ApplicationServices -framework Carbon -framework QuartzCore -framework ScreenCaptureKit \
  -o "$APP/Contents/MacOS/AniBehave" \
  Sources/Config.swift Sources/main.swift

cp Info.plist "$APP/Contents/Info.plist"

if [ -f AppIcon.png ]; then
  echo "Making icon…"
  ICONSET="$(mktemp -d)/AppIcon.iconset"
  mkdir -p "$ICONSET"
  for sz in 16 32 128 256 512; do
    sips -z $sz $sz AppIcon.png --out "$ICONSET/icon_${sz}x${sz}.png" >/dev/null
    sips -z $((sz*2)) $((sz*2)) AppIcon.png --out "$ICONSET/icon_${sz}x${sz}@2x.png" >/dev/null
  done
  iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
fi

# Signing. With the "AniBehave Signing" certificate in your keychain (made once, see the
# README), every build carries the same signature, so macOS keeps AniBehave's Accessibility
# and Screen Recording permissions when you replace the app. Without it, it's signed ad hoc
# and macOS treats each build as a new app.
CERT_NAME="AniBehave Signing"
CERT_HASH="$(security find-identity -p codesigning 2>/dev/null \
  | awk -v name="\"$CERT_NAME\"" 'index($0, name) { print $2; exit }' || true)"
if [ -n "$CERT_HASH" ]; then
  echo "Signing with \"$CERT_NAME\"…"
  if ! codesign --force --deep --sign "$CERT_HASH" "$APP"; then
    echo "Couldn't sign with \"$CERT_NAME\". In Keychain Access, open that certificate, set"
    echo "Trust > Code Signing to Always Trust, then run this again. (Signed ad hoc for now.)"
    codesign --force --deep --sign - "$APP"
  fi
else
  echo "Signing ad hoc. No \"$CERT_NAME\" certificate in your keychain, so macOS will ask for"
  echo "Accessibility and Screen Recording again for this build. See the README to make one."
  codesign --force --deep --sign - "$APP"
fi

echo "Done: $(pwd)/$APP"

# bash build.sh --install: also quit the running AniBehave, put this build in
# /Applications in its place and open it.
if [ "${1:-}" = "--install" ]; then
  echo "Installing…"
  osascript -e 'tell application id "local.anibehave" to quit' >/dev/null 2>&1 || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    pgrep -x AniBehave >/dev/null || break
    sleep 0.3
  done
  pkill -x AniBehave 2>/dev/null || true
  rm -rf "/Applications/AniBehave.app"
  ditto "$APP" "/Applications/AniBehave.app"
  open "/Applications/AniBehave.app"
  echo "Installed and opened: /Applications/AniBehave.app"
else
  echo "Move it to /Applications, then open it. (Or run: bash build.sh --install)"
fi

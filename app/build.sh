#!/bin/zsh
# Build Ownscribe.app: swift build + model recipes + icon + signing.
set -euo pipefail
cd "${0:A:h}"
APP=build/Ownscribe.app
# The Developer ID key lives in its own keychain, whose random password is kept in the login keychain,
# so codesign can use the key without a prompt. Unlock it (after a reboot it is locked).
SIGNING_KC=~/Library/Keychains/ownscribe-signing.keychain-db
if [[ -f $SIGNING_KC ]] && KC_PASS=$(security find-generic-password -a ownscribe -s ownscribe-signing-keychain -w 2>/dev/null); then
  security unlock-keychain -p "$KC_PASS" "$SIGNING_KC"
fi
# Developer ID when the certificate is in the keychain (distribution), else Apple Development, else ad hoc.
if [[ -n ${OWNSCRIBE_SIGN_IDENTITY:-} ]]; then IDENTITY=$OWNSCRIBE_SIGN_IDENTITY
elif security find-identity -v -p codesigning | grep -q "Developer ID Application"; then IDENTITY="Developer ID Application"
else IDENTITY="Apple Development"; fi

swift build -c release
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/Ownscribe "$APP/Contents/MacOS/"
# Symbols are 3.5 of the binary's 8 MB: keep them beside the app, for reading crash reports, not in it.
rm -rf build/Ownscribe.dSYM
dsymutil .build/release/Ownscribe -o build/Ownscribe.dSYM
strip -x "$APP/Contents/MacOS/Ownscribe"
cp Resources/Info.plist "$APP/Contents/"
ICONSET=build/AppIcon.iconset
mkdir -p "$ICONSET"
[[ Icon/icon-1024.png -nt Icon/make_icon.swift ]] || swift Icon/make_icon.swift Icon/icon-1024.png
for s in 16 32 128 256 512; do
  sips -z $s $s Icon/icon-1024.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) Icon/icon-1024.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
# model recipes only: the weights are fetched from the original repo and assembled on first launch
cp -R Recipes "$APP/Contents/Resources/Recipes"
SIGN_LOG=$(mktemp)
if codesign --force --options runtime --timestamp --entitlements Resources/Ownscribe.entitlements \
     --sign "$IDENTITY" "$APP" 2>"$SIGN_LOG"; then
  echo "signed: $(codesign -dvv "$APP" 2>&1 | grep -m1 '^Authority=')"
elif [[ -n ${OWNSCRIBE_SIGN_IDENTITY:-} ]]; then
  cat "$SIGN_LOG" >&2
  echo "could not sign with $IDENTITY" >&2; exit 1
else
  # ad hoc: runs here, but Accessibility must be granted again after every build
  codesign --force --sign - "$APP"
  echo "signed ad hoc (no usable identity; is the keychain unlocked?)"
fi
echo "built $APP"

#!/bin/zsh
# Build, sign with Developer ID, notarize and staple Ownscribe, then package it for a GitHub release:
# a disk image to drag into Applications (the usual way to install a Mac app) and a zip.
# Once per Mac:
#   Developer ID key + certificate (a .p12 exported from the old Mac) in a dedicated keychain:
#     KP=$(openssl rand -hex 24); KC=~/Library/Keychains/ownscribe-signing.keychain-db
#     security create-keychain -p "$KP" $KC && security set-keychain-settings $KC
#     security import devid.p12 -k $KC -f pkcs12 -T /usr/bin/codesign
#     security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$KP" $KC
#     security list-keychains -d user -s ~/Library/Keychains/login.keychain-db $KC
#     security add-generic-password -U -a ownscribe -s ownscribe-signing-keychain -w "$KP"
#   xcrun notarytool store-credentials ownscribe --key <AuthKey_XXXX.p8> --key-id <KEY ID> --issuer <ISSUER ID>
set -euo pipefail
cd "${0:A:h}"
VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" Resources/Info.plist)
APP=build/Ownscribe.app
ZIP=build/Ownscribe-$VERSION.zip
DMG=build/Ownscribe-$VERSION.dmg

security find-identity -v -p codesigning | grep -q "Developer ID Application" \
  || { echo "No Developer ID Application certificate in the keychain"; exit 1; }
swift test
OWNSCRIBE_SIGN_IDENTITY="Developer ID Application" ./build.sh
codesign --verify --strict --deep "$APP"

rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"
xcrun notarytool submit "$ZIP" --keychain-profile ownscribe --wait
xcrun stapler staple "$APP"
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"   # zip again so the download carries the stapled ticket
spctl --assess --type execute --verbose "$APP"

# The disk image: the app beside a link to Applications. Signed and notarized itself, so Gatekeeper
# checks it once on open, offline too thanks to the stapled ticket.
STAGE=$(mktemp -d)
ditto "$APP" "$STAGE/Ownscribe.app"
ln -s /Applications "$STAGE/Applications"
rm -f "$DMG"
hdiutil create -volname Ownscribe -srcfolder "$STAGE" -fs HFS+ -format ULFO -ov "$DMG" >/dev/null
rm -rf "$STAGE"
codesign --sign "Developer ID Application" --timestamp "$DMG"
xcrun notarytool submit "$DMG" --keychain-profile ownscribe --wait
xcrun stapler staple "$DMG"
spctl --assess --type open --context context:primary-signature --verbose "$DMG"

# Symbols for this exact build, to read its crash reports later.
ditto -c -k --keepParent build/Ownscribe.dSYM "build/Ownscribe-$VERSION.dSYM.zip"

shasum -a 256 "$DMG" "$ZIP"
echo "ready: $DMG $ZIP"
echo "  cp $DMG build/Ownscribe.dmg; cp $ZIP build/Ownscribe.zip"
echo "  gh release create v$VERSION $DMG $ZIP build/Ownscribe.dmg build/Ownscribe.zip"

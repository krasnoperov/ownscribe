#!/bin/zsh
# Build, sign with Developer ID, notarize and staple Ownscribe, then zip it for a GitHub release.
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

security find-identity -v -p codesigning | grep -q "Developer ID Application" \
  || { echo "No Developer ID Application certificate in the keychain"; exit 1; }
OWNSCRIBE_SIGN_IDENTITY="Developer ID Application" ./build.sh
codesign --verify --strict --deep "$APP"

rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"
xcrun notarytool submit "$ZIP" --keychain-profile ownscribe --wait
xcrun stapler staple "$APP"
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"   # zip again so the download carries the stapled ticket
spctl --assess --type execute --verbose "$APP"
shasum -a 256 "$ZIP"
echo "ready: $ZIP  (gh release create v$VERSION $ZIP)"

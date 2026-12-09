#!/bin/bash
# Builds, notarizes and staples build/NeverOnTop.dmg for a GitHub release.
#
# One-time setup:
#   1. A "Developer ID Application" certificate in your keychain
#      (Xcode → Settings → Accounts → Manage Certificates → + → Developer ID Application).
#   2. Saved notarization credentials (asks for an app-specific password from account.apple.com):
#        xcrun notarytool store-credentials notarytool --apple-id <Apple ID> --team-id <Team ID>
#      Use another profile name by setting NOTARY_PROFILE.
set -euo pipefail
cd "$(dirname "$0")"

PROFILE="${NOTARY_PROFILE:-notarytool}"
IDENTITY="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning \
    | awk -F'"' '/Developer ID Application/ {print $2; exit}')}"
if [ -z "$IDENTITY" ]; then
    echo "error: no 'Developer ID Application' certificate found; Apple only notarizes those." >&2
    exit 1
fi
if ! xcrun notarytool history --keychain-profile "$PROFILE" >/dev/null 2>&1; then
    echo "error: no notarytool credentials saved as '$PROFILE'. Run:" >&2
    echo "  xcrun notarytool store-credentials $PROFILE --apple-id <Apple ID> --team-id <Team ID>" >&2
    exit 1
fi

SIGN_IDENTITY="$IDENTITY" ./build.sh

APP=build/NeverOnTop.app
DMG=build/NeverOnTop.dmg
STAGE=build/dmg
rm -rf "$STAGE" "$DMG"
mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -quiet -volname NeverOnTop -srcfolder "$STAGE" -format UDZO "$DMG"
rm -rf "$STAGE"
codesign --force --timestamp --sign "$IDENTITY" "$DMG"

echo "Submitting to Apple (usually takes a few minutes)…"
xcrun notarytool submit "$DMG" --keychain-profile "$PROFILE" --wait
xcrun stapler staple "$DMG"
spctl --assess --type open --context context:primary-signature -v "$DMG"
echo "Notarized $DMG"

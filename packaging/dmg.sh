#!/bin/bash
# Usage: packaging/dmg.sh [--notarize KEYCHAIN_PROFILE]
# Builds the app and puts it in a signed DMG. With --notarize, also has Apple check it.
# Save the profile once with: xcrun notarytool store-credentials KEYCHAIN_PROFILE
set -euo pipefail

die() { echo "dmg.sh: $*" >&2; exit 1; }

profile=""
case ${1:-} in
    "") ;;
    --notarize) profile=${2:-}; [ -n "$profile" ] || die "--notarize needs the name of a Keychain profile" ;;
    *) die "unknown option: $1" ;;
esac

cd "$(dirname "$0")/.."
packaging/build.sh --release
app="build/Complete Blood Work.app"
packaging/check.sh "$app"
info=$(codesign -dvv "$app" 2>&1)
signer=$(awk -F= '/^Authority=Developer ID Application/ {print $2; exit}' <<<"$info")
[ -n "$signer" ] || die "a DMG for other people needs a Developer ID certificate"

dmg="build/Complete-Blood-Work-$(plutil -extract CFBundleShortVersionString raw -o - "$app/Contents/Info.plist").dmg"
stage=$(mktemp -d build/.dmg.XXXXXX)
trap 'rm -rf "$stage"' EXIT
ditto "$app" "$stage/Complete Blood Work.app"
ln -s /Applications "$stage/Applications"
hdiutil create -quiet -ov -volname "Complete Blood Work" -srcfolder "$stage" -fs HFS+ -format UDZO "$dmg"
codesign --force --timestamp --sign "$signer" "$dmg"
codesign --verify --strict "$dmg"

if [ -n "$profile" ]; then
    xcrun notarytool submit "$dmg" --keychain-profile "$profile" --wait
    xcrun stapler staple "$dmg"
    spctl --assess --type open --context context:primary-signature --verbose "$dmg"
fi
echo "Made: $PWD/$dmg"

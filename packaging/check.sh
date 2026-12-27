#!/bin/bash
# Usage: packaging/check.sh "path/to/Complete Blood Work.app"
set -euo pipefail

die() { echo "check.sh: FAIL: $*" >&2; exit 1; }

[ $# = 1 ] || die "give the path to the .app"
app=$1
plist="$app/Contents/Info.plist"
exe="$app/Contents/MacOS/complete_blood_work"
key() { plutil -extract "$1" raw -o - "$plist" 2>/dev/null || true; }

plutil -lint -s "$plist" || die "Info.plist is missing or invalid"
[ -x "$exe" ] && [ "$(key CFBundleExecutable)" = complete_blood_work ] || die "executable is missing"
[ "$(lipo -archs "$exe" 2>/dev/null || true)" = arm64 ] || die "executable is not arm64"
[ "$(key LSUIElement)" = true ] || die "LSUIElement is not true"
[ "$(key CFBundleIdentifier)" = com.menloparklab.completebloodwork ] || die "wrong bundle identifier"
[ "$(key CFBundleIconFile)" = AppIcon ] && [ -s "$app/Contents/Resources/AppIcon.icns" ] || die "icon is missing"
codesign --verify --strict "$app" || die "signature does not verify"

info=$(codesign -dv "$app" 2>&1)
team=$(awk -F= '/^TeamIdentifier=/ {print $2}' <<<"$info")
if [ -n "$team" ] && [ "$team" != "not set" ]; then
    echo "TeamIdentifier=$team"
    codesign -d -r- "$app" 2>/dev/null | grep 'designated =>'
else
    echo "Ad hoc signature (no team)"
fi
echo "OK: $app"

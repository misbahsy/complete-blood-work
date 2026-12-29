#!/bin/bash
# Usage: packaging/build.sh [--binary PATH] [--adhoc | --release]
set -euo pipefail

die() { echo "build.sh: $*" >&2; exit 1; }

binary="" adhoc=0 stamp=--timestamp=none
while [ $# -gt 0 ]; do
    case $1 in
        --binary) [ $# -ge 2 ] || die "--binary needs a path"
            [ -f "$2" ] || die "no such file: $2"
            binary="$(cd "$(dirname "$2")" && pwd)/$(basename "$2")"; shift 2 ;;
        --adhoc) adhoc=1; shift ;;
        --release) stamp=--timestamp; shift ;; # Apple only checks apps with its own timestamp.
        *) die "unknown option: $1" ;;
    esac
done

cd "$(dirname "$0")/.."

# macOS ties privacy permissions to the signing identity, so it must stay the same.
if [ "$adhoc" = 1 ]; then
    identity=-
    echo "warning: ad hoc signature. macOS will ask for permissions again after each build." >&2
elif [ -n "${CBW_SIGN_ID:-}" ]; then
    identity=$CBW_SIGN_ID
else
    ids=$(security find-identity -v -p codesigning)
    identity=$(awk '/"Developer ID Application/ {print $2; exit}' <<<"$ids")
    [ -n "$identity" ] || identity=$(awk '/"Apple Development/ {print $2; exit}' <<<"$ids")
    [ -n "$identity" ] || die "no signing certificate found. Set CBW_SIGN_ID, or pass --adhoc."
fi

mkdir -p build/icon
if [ -z "$binary" ]; then
    export PATH="$HOME/.blood/bin:$PATH"
    blood build complete_blood_work.main -o build/complete_blood_work
    binary=$PWD/build/complete_blood_work
fi

stage=$(mktemp -d build/.stage.XXXXXX)
trap 'rm -rf "$stage"' EXIT

hash=$(shasum -a 256 packaging/icon.swift | cut -d' ' -f1)
if [ ! -f build/icon/AppIcon.icns ] || [ "$(cat build/icon/hash 2>/dev/null || true)" != "$hash" ]; then
    swift packaging/icon.swift build/icon/icon.png
    mkdir "$stage/AppIcon.iconset"
    for size in 16 32 128 256 512; do
        sips -z $size $size build/icon/icon.png --out "$stage/AppIcon.iconset/icon_${size}x${size}.png" >/dev/null
        sips -z $((size * 2)) $((size * 2)) build/icon/icon.png --out "$stage/AppIcon.iconset/icon_${size}x${size}@2x.png" >/dev/null
    done
    iconutil -c icns "$stage/AppIcon.iconset" -o build/icon/AppIcon.icns
    echo "$hash" > build/icon/hash
fi

app="$stage/Complete Blood Work.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp packaging/Info.plist "$app/Contents/Info.plist"
cp -X "$binary" "$app/Contents/MacOS/complete_blood_work"
chmod 755 "$app/Contents/MacOS/complete_blood_work"
cp build/icon/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"

# macOS has no `timeout`; the alarm stops codesign if a keychain prompt blocks it.
status=0
perl -e 'alarm shift; exec @ARGV' 60 \
    codesign --force --options runtime "$stamp" --entitlements packaging/entitlements.plist --sign "$identity" "$app" || status=$?
[ "$status" != 142 ] || die "codesign did not finish in 60s. A keychain prompt may be waiting on screen."
[ "$status" = 0 ] || die "codesign failed (exit $status)"
codesign --verify --strict "$app"

final="build/Complete Blood Work.app"
[ ! -e "$final" ] || mv "$final" "$stage/old.app"
mv "$app" "$final"

info=$(codesign -dvv "$final" 2>&1)
signer=$(awk -F= '/^Authority=/ {print $2; exit}' <<<"$info")
echo "Built: $PWD/$final"
echo "Signed with: ${signer:-ad hoc}"

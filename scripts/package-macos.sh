#!/bin/bash
# Create a Developer ID distribution from the current source tree. Never fall
# back to ad hoc signing or package a pre-existing app from the user's machine.
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ "$(uname -s)" != Darwin || "$(uname -m)" != arm64 ]]; then
    echo "Run the release build on an Apple silicon Mac." >&2
    exit 1
fi
identity="${DEVELOPER_ID_APPLICATION:-}"
if [[ -z "$identity" ]]; then
    identity="$(security find-identity -p codesigning -v |
        awk '/"Developer ID Application:/ {print $2}' | sort -u)"
fi
if [[ ! "$identity" =~ ^[0-9A-Fa-f]{40}$ ]]; then
    echo "Select one Developer ID Application certificate by fingerprint in DEVELOPER_ID_APPLICATION." >&2
    exit 1
fi

./scripts/build-app.sh
stage="$(mktemp -d "$PWD/.build/distribution.XXXXXX")"
app="$stage/Sightline.app"
ditto --noextattr --noqtn dist/Sightline.app "$app"
version="$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")"
name="Sightline-$version-macos-arm64.dmg"
image="$stage/$name"
runtime="$app/Contents/Resources/Python"
plutil -lint Resources/Sightline.entitlements

# Sign the libraries and interpreter first. Only the host app needs audio input.
sign_code() {
    codesign --force --timestamp --options runtime --sign "$identity" "$@"
}
while IFS= read -r -d '' lib; do
    sign_code "$lib"
done < <(find "$runtime" -type f \( -name '*.dylib' -o -name '*.so' \) -print0)
sign_code --identifier com.guxie.sightline.python "$runtime/bin/python3.12"
sign_code --entitlements Resources/Sightline.entitlements "$app"
codesign --verify --strict --deep --verbose=2 "$app"
grep -q '^Authority=Developer ID Application:' <<<"$(codesign -dvv "$app" 2>&1)"
lipo -verify_arch arm64 "$app/Contents/MacOS/Sightline"
"$runtime/bin/python3.12" -I -B -c "import av, aiortc, cryptography, pylibsrtp"

swiftc -parse-as-library -swift-version 5 -warnings-as-errors Design/generate-dmg.swift -o "$stage/installer-art"
"$stage/installer-art" "$stage"
uvx --from dmgbuild==2.0.0 dmgbuild -s Design/dmg-settings.py -D "stage=$stage" Sightline "$image"
codesign --force --timestamp --sign "$identity" --identifier com.guxie.sightline.dmg "$image"
codesign --verify --strict "$image"
hdiutil verify "$image"

# Packaging software can add Finder metadata after signing. Check the app as
# distributed and as installed, including the copy's transport after unmount.
mount="$stage/mounted"
mkdir -p "$mount" "$stage/Applications"
if diskutil image attach --help >/dev/null 2>&1; then
    diskutil image attach --readOnly --nobrowse --mountPoint "$mount" "$image"
else
    hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$mount" "$image"
fi
unmount_image() { diskutil eject "$mount" >/dev/null; }
trap unmount_image EXIT
test "$(readlink "$mount/Applications")" = /Applications
codesign --verify --strict --deep "$mount/Sightline.app"
installed="$stage/Applications/Sightline.app"
ditto "$mount/Sightline.app" "$installed"
unmount_image
trap - EXIT
codesign --verify --strict --deep "$installed"
"$installed/Contents/Resources/Python/bin/python3.12" -I -B -c '
import av, aiortc, pathlib, sys, sysconfig
assert sysconfig.get_config_var("BINDIR") == str(pathlib.Path(sys.prefix) / "bin")
assert pathlib.Path(av.__file__).is_relative_to(sys.prefix)
assert pathlib.Path(aiortc.__file__).is_relative_to(sys.prefix)
'
SIGHTLINE_TEST_BUNDLE="$installed" swift test -Xswiftc -warnings-as-errors --filter LoopbackTests \
    2>&1 | tee "$stage/loopback.log"
grep -q 'testCompleteLoopbackLiveAudioVideoDictationToolAndUsage.*passed' "$stage/loopback.log"
grep -q 'testFirstTurnNeedsRealUplinkBeforeAstraReply.*passed' "$stage/loopback.log"
grep -q 'testUnauthorizedOpenAIKeyZerosLiveChargeAndReapsBridge.*passed' "$stage/loopback.log"
open -g -n -W "$installed" --args --proof "$stage/proof"
test -s "$stage/proof/13-history.png"
test -s "$stage/proof/03-thinking.png"
test -s "$stage/proof/compact-dark.png"
codesign --verify --strict --deep "$installed"
if [[ -n "${NOTARY_PROFILE:-}" ]]; then
    xcrun notarytool submit "$image" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$image"
    xcrun stapler validate "$image"
    spctl --assess --type open --context context:primary-signature "$image"
else
    echo "No NOTARY_PROFILE specified. Notarize and staple the image before publishing." >&2
fi
cp "$image" "dist/$name"
(cd dist && shasum -a 256 "$name" > "$name.sha256")
printf 'Built %s/dist/%s\n' "$PWD" "$name"

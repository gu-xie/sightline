#!/bin/bash
# Create a Developer ID distribution from the current source tree. Never fall
# back to ad hoc signing or package a pre-existing app from the user's machine.
set -euo pipefail
cd "$(dirname "$0")/.."

if (( $# > 1 )) || [[ $# == 1 && $1 != --check-notary ]]; then
    echo "Usage: $0 [--check-notary]" >&2
    exit 2
fi
if [[ "$(uname -s)" != Darwin || "$(uname -m)" != arm64 ]]; then
    echo "Run the release build on an Apple silicon Mac." >&2
    exit 1
fi

# Opt in per checkout. An explicit empty environment override builds locally.
# Only the profile name belongs in Git config. Apple owns the credential.
if [[ -z "${NOTARY_PROFILE+x}" && -e .git ]]; then
    NOTARY_PROFILE="$(git config --local --no-includes --get sightline.notaryProfile)" || {
        if [[ $? != 1 ]]; then
            echo "Cannot read the repository's notarization settings." >&2
            exit 1
        fi
    }
fi
if [[ -n "${NOTARY_PROFILE:-}" ]]; then
    python3 -I -B scripts/check-notary.py "$NOTARY_PROFILE"
elif [[ "${1:-}" == --check-notary ]]; then
    echo "Set sightline.notaryProfile in local Git config or supply NOTARY_PROFILE." >&2
    exit 1
fi
if [[ "${1:-}" == --check-notary ]]; then
    echo "Apple accepted the saved profile. Nothing was submitted."
    exit 0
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
plutil -insert SightlineRelease -bool true "$app/Contents/Info.plist"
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
sparkle="$app/Contents/Frameworks/Sparkle.framework"
sign_code "$sparkle/Versions/B/Autoupdate"
sign_code "$sparkle/Versions/B/Updater.app"
sign_code "$sparkle"
sign_code --entitlements Resources/Sightline.entitlements "$app"
codesign --verify --strict --deep --verbose=2 "$app"
if [[ -n "${NOTARY_PROFILE:-}" ]]; then
    # Sign the build tool with a stable identity so only it needs access to
    # the update key. Never include the signer in the application or DMG.
    signer="$stage/UpdateFeed"
    swiftc -parse-as-library -swift-version 5 -warnings-as-errors scripts/update-feed.swift -o "$signer"
    codesign --force --options runtime --timestamp=none --sign "$identity" \
        --identifier com.guxie.sightline.release-signer "$signer"
    "$signer" check "$app/Contents/Info.plist"
fi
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
grep -q 'testSolCorrectsOnlyRejectedTimingBeforeConnecting.*passed' "$stage/loopback.log"
grep -q 'testSolWithoutT3RequiresExplicitChoiceAfterToolRejection.*passed' "$stage/loopback.log"
grep -q 'testUnknownSolRejectionStopsWithoutRetryOrCharge.*passed' "$stage/loopback.log"
open -g -n -W "$installed" --args --proof "$stage/proof"
test -s "$stage/proof/13-history.png"
test -s "$stage/proof/03-thinking.png"
test -s "$stage/proof/compact-dark.png"
test -s "$stage/proof/updates-ready.png"
test -s "$stage/proof/menu-update.png"
test -s "$stage/proof/live-rejection.png"
codesign --verify --strict --deep "$installed"
if [[ -n "${NOTARY_PROFILE:-}" ]]; then
    # Never retry a submission automatically. Apple can accept an upload even
    # when the connection drops before the client receives its response.
    if ! xcrun notarytool submit "$image" --keychain-profile "$NOTARY_PROFILE" --wait </dev/null; then
        echo "Notarization did not finish. Check notarytool history before resubmitting." >&2
        exit 1
    fi
    xcrun stapler staple "$image"
    xcrun stapler validate "$image"
    spctl --assess --type open --context context:primary-signature "$image"
    # Stapling changes the DMG. Both the signature and size cover the final bytes.
    "$signer" publish "$installed/Contents/Info.plist" "$image"
    Transport/.venv/bin/python -I -B scripts/verify-update.py "$installed/Contents/Info.plist" "$stage"
    cp "$stage/appcast.xml" dist/appcast.xml
else
    echo "No NOTARY_PROFILE specified. Notarize and staple the image before publishing." >&2
fi
cp "$image" "dist/$name"
(cd dist && shasum -a 256 "$name" > "$name.sha256")
printf 'Built %s/dist/%s\n' "$PWD" "$name"
if [[ -n "${NOTARY_PROFILE:-}" ]]; then
    printf 'Upload %s, %s.sha256 and appcast.xml together to the latest stable GitHub release.\n' "$name" "$name"
fi

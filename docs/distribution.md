# Distributing Sightline

## Install a release

Download the Apple silicon DMG from [GitHub Releases](https://github.com/gu-xie/sightline/releases). The release notes list the version, signing status and SHA-256 digest. Check the download before opening it by placing the matching `.dmg.sha256` file beside it and running the following commands in that folder. Substitute the downloaded version when needed.

```sh
shasum -a 256 -c Sightline-0.1.2-macos-arm64.dmg.sha256
hdiutil verify Sightline-0.1.2-macos-arm64.dmg
codesign --verify --strict --verbose=2 Sightline-0.1.2-macos-arm64.dmg
xcrun stapler validate Sightline-0.1.2-macos-arm64.dmg
```

Drag Sightline to Applications, eject the image and open the installed copy. Quit an older version before replacing it. The app uses the menu bar and requests permissions through Setup. The release contains no API keys or T3 credentials.

Versions through 0.1.1 require a manual upgrade. Starting with 0.1.2, the release app checks the latest stable GitHub release at launch and every four hours. The default is to download in the background and install on normal quit. Use **Settings → Updates** to change these preferences or check immediately. Ad hoc builds, offline demos and UI proof runs never start the updater.

## Prepare a signed image

Increment both the three-part marketing version and the integer build number in `Resources/Info.plist`. Sparkle compares build numbers. Run on Apple silicon with Xcode, the Swift 6 toolchain, uv and a valid Developer ID Application identity. Run `./scripts/verify.sh` first. The packaging script selects the sole matching certificate or accepts a specific certificate fingerprint via `DEVELOPER_ID_APPLICATION`. Keep Apple credentials in Keychain.

To reuse a saved [Apple notarytool profile](https://developer.apple.com/documentation/technotes/tn3147-migrating-to-the-latest-notarization-tool#Save-credentials-in-the-keychain), set its name once in this repository's local Git config. The second command reads submission history to check access without building or uploading anything.

```sh
git config --local sightline.notaryProfile "your-keychain-profile"
./scripts/package-macos.sh --check-notary
```

With a profile configured, the following command **submits the signed disk image to Apple**. It does not publish to GitHub.

```sh
./scripts/package-macos.sh
```

The script rebuilds Sightline, signs nested libraries, Sparkle helpers, the Python interpreter and the host app with the hardened runtime and secure timestamps, and signs a read-only disk image. Only the Swift host requests audio input. The app and its nested code are checked again after packaging. The script mounts a private copy, checks the Applications link, copies the app to a fresh folder and ejects the image. Local WebRTC and UI tests then run against the installed copy.

The script checks access before building, submits the DMG once, staples and verifies the ticket, and runs Gatekeeper assessment. If Keychain is unavailable, unlock the Mac and run the read-only check again. If the connection failed during submission, check `xcrun notarytool history --keychain-profile "your-keychain-profile"` before trying another upload.

An explicit `NOTARY_PROFILE` overrides the repository setting. Use `NOTARY_PROFILE='' ./scripts/package-macos.sh` to build a signed local candidate and checksum without submitting. This is also the default in repositories without a profile. Remove the local preference with `git config --local --unset sightline.notaryProfile`. This leaves the Keychain entry intact.

Notarization is separate from Developer ID signing. See Apple’s guides to [distribution signing](https://developer.apple.com/documentation/xcode/creating-distribution-signed-code-for-the-mac), [packaging](https://developer.apple.com/documentation/xcode/packaging-mac-software-for-distribution) and [notarization](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution).

## Sign and publish updates

The notarized build signs the **final stapled DMG** and the exact bytes of `appcast.xml` with a separate Ed25519 key. The public key ships in `Resources/Info.plist`. The private key stays in the release Mac’s local Keychain. The packaging script signs the helper in `scripts/update-feed.swift` with the same Developer ID and a stable identifier, checks the public key before submitting and stops on missing or mismatched credentials. Keep that signing identity and key available for subsequent releases. The helper and private key stay out of the app.

A separate fork needs its own bundle ID, GitHub release URLs, signing service and public key. Change these in the app, signer and verifier before distributing a fork. For a **new distribution only**, remove the old `SUPublicEDKey`, compile and sign the helper as in `scripts/package-macos.sh`, then run `UpdateFeed initialize Resources/Info.plist` and set `SUPublicEDKey` to the printed public key. Never initialize a replacement to recover from a failed lookup. Existing installations trust their pinned key.

Publish the DMG, its SHA-256 checksum and the signed feed together. The feed is served from the latest stable release at `https://github.com/gu-xie/sightline/releases/latest/download/appcast.xml`. Editing the XML or image after signing invalidates the update. From a verified, tagged commit with the matching tag already pushed, prepare the draft with these commands.

```sh
version="$(plutil -extract CFBundleShortVersionString raw Resources/Info.plist)"
image="Sightline-$version-macos-arm64.dmg"
Transport/.venv/bin/python -I -B scripts/verify-update.py Resources/Info.plist dist
(cd dist && shasum -a 256 -c "$image.sha256")
gh release create "v$version" --draft --verify-tag --title "Sightline $version for macOS" \
  "dist/$image" "dist/$image.sha256" dist/appcast.xml
```

Add release notes and check all three asset digests before publishing the draft as the latest stable release. Download the feed through the latest URL and both versioned files into an empty directory. Repeat the signature verifier with that directory in place of `dist`, then run the checksum, ticket, Gatekeeper and fresh installation checks on the public download. Keep every stable release’s versioned DMG available to clients that have already fetched its feed.

## Runtime contents

The host builds from the Swift sources in this repository. The separate WebRTC process uses [CPython](https://github.com/python/cpython) from a [uv-managed standalone build](https://github.com/astral-sh/python-build-standalone), [aiortc](https://github.com/aiortc/aiortc) and [PyAV](https://github.com/PyAV-Org/PyAV). PyAV includes [FFmpeg](https://ffmpeg.org/) and its codec libraries. See the [PyAV dependency build recipes](https://github.com/PyAV-Org/pyav-ffmpeg) and [locked package versions and hashes](../Transport/uv.lock).

The application license is in `Sightline.app/Contents/Resources/LICENSE`. [Sparkle](https://sparkle-project.org/) ships in `Contents/Frameworks` with its license in `Contents/Resources/Sparkle-LICENSE`. Python’s license is in `Contents/Resources/Python/lib/python3.12/LICENSE.txt`. Installed packages retain their respective license files under `site-packages/*.dist-info/`. The [dmgbuild](https://github.com/dmgbuild/dmgbuild) package creates the Finder layout at build time.

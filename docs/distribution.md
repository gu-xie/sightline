# Distributing Sightline

## Install a release

Download the Apple silicon DMG from [GitHub Releases](https://github.com/gu-xie/sightline/releases). The release notes list the version, signing status and SHA-256 digest. Check the download before opening it by placing the matching `.dmg.sha256` file beside it and running the following commands in that folder. Substitute the downloaded version when needed.

```sh
shasum -a 256 -c Sightline-0.1.1-macos-arm64.dmg.sha256
hdiutil verify Sightline-0.1.1-macos-arm64.dmg
codesign --verify --strict --verbose=2 Sightline-0.1.1-macos-arm64.dmg
xcrun stapler validate Sightline-0.1.1-macos-arm64.dmg
```

Drag Sightline to Applications, eject the image and open the installed copy. Quit an older version before replacing it. The app uses the menu bar and requests permissions through Setup. The release contains no API keys or T3 credentials.

## Prepare a signed image

Run on Apple silicon with Xcode, the Swift 6 toolchain, uv and a valid Developer ID Application identity. Run `./scripts/verify.sh` first. The packaging script selects the sole matching certificate or accepts a specific certificate fingerprint via `DEVELOPER_ID_APPLICATION`. Keep Apple credentials in Keychain.

```sh
NOTARY_PROFILE="your-keychain-profile" ./scripts/package-macos.sh
```

The script rebuilds Sightline, signs nested libraries, the Python interpreter and the host app with the hardened runtime and secure timestamps, and signs a read-only disk image. Only the Swift host requests audio input. The app and its nested code are checked again after packaging. The script mounts a private copy, checks the Applications link, copies the app to a fresh folder and ejects the image. Local WebRTC and UI tests then run against the installed copy.

With `NOTARY_PROFILE` set, the script submits the DMG, staples the ticket, checks the ticket and runs Gatekeeper assessment. With no profile it stops after creating a signed local candidate and checksum. Notarization is separate from Developer ID signing. See Apple’s guides to [distribution signing](https://developer.apple.com/documentation/xcode/creating-distribution-signed-code-for-the-mac), [packaging](https://developer.apple.com/documentation/xcode/packaging-mac-software-for-distribution) and [notarization](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution).

For a notarized release, verify the final stapled DMG before publishing. Compute the checksum **after** stapling. Publish only the intended image and matching checksum, then download them from the public release and repeat the verification.

## Runtime contents

The host builds from the Swift sources in this repository. The separate WebRTC process uses [CPython](https://github.com/python/cpython) from a [uv-managed standalone build](https://github.com/astral-sh/python-build-standalone), [aiortc](https://github.com/aiortc/aiortc) and [PyAV](https://github.com/PyAV-Org/PyAV). PyAV includes [FFmpeg](https://ffmpeg.org/) and its codec libraries. See the [PyAV dependency build recipes](https://github.com/PyAV-Org/pyav-ffmpeg) and [locked package versions and hashes](../Transport/uv.lock).

The application license is in `Sightline.app/Contents/Resources/LICENSE`. Python’s license is in `Contents/Resources/Python/lib/python3.12/LICENSE.txt`. Installed packages retain their respective license files under `site-packages/*.dist-info/`. The [dmgbuild](https://github.com/dmgbuild/dmgbuild) package creates the Finder layout at build time.

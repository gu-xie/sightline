#!/bin/bash
# Build a local .app that can run after the repository has moved or gone offline.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ "$(uname -s)" != Darwin ]]; then echo "Building the .app requires macOS." >&2; exit 1; fi
export UV_PROJECT_ENVIRONMENT="$PWD/Transport/.venv"
uv sync --project Transport --managed-python --python 3.12 --locked
swift build -c release --product Sightline -Xswiftc -warnings-as-errors
bin="$(swift build -c release --show-bin-path)"
mkdir -p dist .build
stage="$(mktemp -d "$PWD/.build/bundle.XXXXXX")"
app="$stage/Sightline.app"
resources="$app/Contents/Resources"
mkdir -p "$app/Contents/MacOS" "$resources/Transport"
cp Resources/Info.plist "$app/Contents/"
cp "$bin/Sightline" "$app/Contents/MacOS/"
cp LICENSE "$resources/LICENSE"
cp Transport/{bridge,media_tracks,protocol}.py "$resources/Transport/"
swiftc -swift-version 5 -warnings-as-errors Sources/Sightline/Brand.swift Design/generate-icon.swift -o "$stage/icon"
"$stage/icon" "$stage/Sightline.iconset"
iconutil -c icns "$stage/Sightline.iconset" -o "$resources/Sightline.icns"
Transport/.venv/bin/python -I -B scripts/embed-python.py "$resources/Python"
"$resources/Python/bin/python3.12" -I -B -c '
import sys, pathlib, av, aiortc
assert pathlib.Path(av.__file__).is_relative_to(sys.prefix)
assert pathlib.Path(aiortc.__file__).is_relative_to(sys.prefix)
assert sys.prefix.endswith("Contents/Resources/Python")
'
plutil -lint "$app/Contents/Info.plist"
codesign --force --sign - --timestamp=none "$app"
codesign --verify --strict --deep "$app"
# Bundle resources must remain portable and independent of this checkout.
if [[ -n "$(find "$app" -type l -lname '/*' -print -quit)" ]]; then
    echo "Unexpected absolute link inside Sightline.app" >&2
    exit 1
fi
if [[ -e dist/Sightline.app ]]; then
    mv dist/Sightline.app "$stage/previous.app"
fi
mv "$app" dist/Sightline.app
printf 'Local build ready at %s/dist/Sightline.app\n' "$PWD"

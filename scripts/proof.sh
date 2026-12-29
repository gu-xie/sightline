#!/bin/bash
# Record only Sightline's own SwiftUI surfaces with synthetic data.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
output="$(mktemp -d "$PWD/.build/proof.XXXXXX")"
dist/Sightline.app/Contents/MacOS/Sightline --proof "$output" --frames
ffmpeg -hide_banner -loglevel error -framerate 10 -i "$output/frame-%04d.png" \
  -vf "format=yuv420p" -c:v libx264 -crf 17 -movflags +faststart \
  "$output/Sightline.mp4"
printf 'Offline UI evidence in %s\n' "$output"

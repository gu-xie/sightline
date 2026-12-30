#!/bin/bash
# Record only Sightline's own SwiftUI surfaces with synthetic data.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
output="$(mktemp -d "$PWD/.build/proof.XXXXXX")"
dist/Sightline.app/Contents/MacOS/Sightline --proof "$output" --frames
# Center the smaller Settings window on the same canvas as the dashboard.
width="$(sips -g pixelWidth "$output/01-ready.png" | awk '/pixelWidth/ {print $2}')"
height="$(sips -g pixelHeight "$output/01-ready.png" | awk '/pixelHeight/ {print $2}')"
ffmpeg -hide_banner -loglevel error -framerate 10 -i "$output/frame-%04d.png" \
  -vf "pad=$width:$height:(ow-iw)/2:(oh-ih)/2:color=0xE5E8EC,setsar=1,format=yuv420p" -c:v libx264 -crf 17 -movflags +faststart \
  "$output/Sightline.mp4"
printf 'Offline UI evidence in %s\n' "$output"

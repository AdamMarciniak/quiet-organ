#!/bin/bash
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
build_dir="${1:-$project_dir/build}"
mkdir -p "$build_dir/Quiet Organ.app/Contents/MacOS"
app_dir="$build_dir/Quiet Organ.app"
clang++ -std=c++17 -O3 -DNDEBUG -fobjc-arc -Wall -Wextra \
  -mmacosx-version-min=12.0 -arch x86_64 -arch arm64 \
  "$project_dir/src/engine.cpp" "$project_dir/src/wave.cpp" \
  "$project_dir/src/manifest.mm" "$project_dir/src/main.mm" \
  -framework AppKit -framework AudioUnit -framework CoreAudio -framework CoreMIDI -framework UniformTypeIdentifiers \
  -o "$app_dir/Contents/MacOS/QuietOrgan"
cat > "$app_dir/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>QuietOrgan</string>
  <key>CFBundleIdentifier</key><string>local.quietorgan.player</string>
  <key>CFBundleName</key><string>Quiet Organ</string>
  <key>CFBundleDisplayName</key><string>Quiet Organ</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.5</string>
  <key>CFBundleVersion</key><string>6</string>
  <key>LSMinimumSystemVersion</key><string>12.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
PLIST
codesign --force --sign - "$app_dir"
printf 'Built %s\n' "$app_dir"

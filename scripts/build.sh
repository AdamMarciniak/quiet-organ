#!/bin/bash
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
build_dir="${1:-$project_dir/build}"
mkdir -p "$build_dir/Quiet Organ.app/Contents/MacOS"
app_dir="$build_dir/Quiet Organ.app"
sparkle="$(bash "$project_dir/scripts/sparkle.sh")"
mkdir -p "$app_dir/Contents/Frameworks"
ditto "$sparkle/Sparkle.framework" "$app_dir/Contents/Frameworks/Sparkle.framework"
clang++ -std=c++17 -O3 -DNDEBUG -fobjc-arc -Wall -Wextra \
  -mmacosx-version-min=10.15 -arch x86_64 -arch arm64 \
  "$project_dir/src/engine.cpp" "$project_dir/src/wave.cpp" \
  "$project_dir/src/manifest.mm" "$project_dir/src/main.mm" "$project_dir/src/TabletServer.mm" "$project_dir/src/StopNames.mm" "$project_dir/src/Localization.mm" \
  "$project_dir/src/LibraryWire.mm" "$project_dir/src/LibraryTransfer.mm" "$project_dir/src/OrganUpdater.mm" "$project_dir/src/PerformanceLog.mm" -framework Security -F"$sparkle" -framework Sparkle -Wl,-rpath,@executable_path/../Frameworks \
  -framework QuartzCore -framework Network -framework AppKit -framework AudioUnit -framework CoreAudio -framework CoreMIDI -weak_framework UniformTypeIdentifiers \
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
  <key>CFBundleShortVersionString</key><string>0.2.13</string>
  <key>CFBundleVersion</key><string>20</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key><array><string>en</string><string>pl</string></array>
  <key>LSMinimumSystemVersion</key><string>10.15</string>
  <key>SUFeedURL</key><string>https://github.com/AdamMarciniak/quiet-organ/releases/latest/download/appcast-v2.xml</string>
  <key>QuietOrganLANFeed</key><string>http://Adams-MacBook-Pro-2.local:48179/appcast-v2.xml</string>
  <key>SUPublicEDKey</key><string>SIZFG1t5wsvbzoBl3oZRV5RGzW3yKDVfrlwE1IlLz24=</string>
  <key>SURequireSignedFeed</key><true/>
  <key>SURequireFeedBundleIdentifier</key><true/>
  <key>SUVerifyUpdateBeforeExtraction</key><true/>
  <key>SUEnableAutomaticChecks</key><false/>
  <key>SUAllowsAutomaticUpdates</key><false/>
  <key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
  <key>NSBonjourServices</key><array><string>_quietorgan._tcp</string><string>_qo-library._tcp</string></array>
  <key>NSLocalNetworkUsageDescription</key><string>Quiet Organ transfers organ libraries between your Macs, connects to your tablet, and can send performance readings on your local network.</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
PLIST
plist="$app_dir/Contents/Info.plist"
if [[ -n "${QUIET_ORGAN_VERSION:-}" ]]; then plutil -replace CFBundleShortVersionString -string "$QUIET_ORGAN_VERSION" "$plist"; fi
if [[ -n "${QUIET_ORGAN_BUILD:-}" ]]; then plutil -replace CFBundleVersion -string "$QUIET_ORGAN_BUILD" "$plist"; fi
# Ship the USB host helper so launching from Finder needs no SDK or shell setup.
adb_tool="${ANDROID_ADB:-$(command -v adb || true)}"
if [[ -z "$adb_tool" ]]; then echo "Install Android platform-tools or set ANDROID_ADB to build USB support." >&2; exit 1; fi
adb_dir="$(dirname "$(perl -MCwd=abs_path -e 'print abs_path(shift)' "$adb_tool")")"
mkdir -p "$app_dir/Contents/Resources"
ditto "$project_dir/resources/pl.lproj" "$app_dir/Contents/Resources/pl.lproj"
cp "$project_dir"/android/res/drawable-nodpi/glass_*.png "$app_dir/Contents/Resources/"
cp "$project_dir/android/res/xml/stop_names.xml" "$app_dir/Contents/Resources/stop_names.xml"
cp "$adb_dir/adb" "$app_dir/Contents/MacOS/adb"
cp "$adb_dir/NOTICE.txt" "$app_dir/Contents/Resources/Android-platform-tools-NOTICE.txt"
codesign --force --sign - "$app_dir/Contents/MacOS/adb"
codesign --force --sign - "$app_dir"
codesign --verify --deep --strict "$app_dir"
printf 'Built %s\n' "$app_dir"

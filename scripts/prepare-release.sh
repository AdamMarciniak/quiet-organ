#!/bin/bash
# Build once and package separate signed feeds for GitHub and LAN delivery.
set -euo pipefail
if [[ $# -ne 3 || ! "$1" =~ ^[0-9]+([.][0-9]+){2}$ || ! "$2" =~ ^[1-9][0-9]*$ ]]; then
    echo "Usage: $0 VERSION BUILD NEW_OUTPUT_DIRECTORY" >&2
    exit 2
fi
version=$1
number=$2
dest=$3
project="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "$(dirname "$dest")"
if [[ -e "$dest" ]]; then echo "Release directory already exists: $dest" >&2; exit 1; fi
stage="$(mktemp -d "$(dirname "$dest")/.quiet-release.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
stage="$(cd "$stage" && pwd)"
sparkle="$(bash "$project/scripts/sparkle.sh")"
QUIET_ORGAN_VERSION="$version" QUIET_ORGAN_BUILD="$number" bash "$project/scripts/build.sh" "$stage/build"
app="$stage/build/Quiet Organ.app"
plist="$app/Contents/Info.plist"
account=local.quietorgan.player
if [[ "$("$sparkle/bin/generate_keys" --account "$account" -p)" != "$(plutil -extract SUPublicEDKey raw "$plist")" ]]; then
    echo "This keychain does not contain the matching Quiet Organ update signer." >&2
    exit 1
fi
mkdir -p "$stage/release/github" "$stage/release/lan"
zip="Quiet-Organ-$version-$number.zip"
ditto -c -k --sequesterRsrc --keepParent "$app" "$stage/release/github/$zip"
ln "$stage/release/github/$zip" "$stage/release/lan/$zip"
lan="$(plutil -extract QuietOrganLANFeed raw "$plist")"
for channel in github lan; do
    prefix="https://github.com/AdamMarciniak/quiet-organ/releases/download/v$version/"
    if [[ "$channel" == lan ]]; then prefix="${lan%/*}/"; fi
    "$sparkle/bin/generate_appcast" --account "$account" --maximum-deltas 0 --download-url-prefix "$prefix" "$stage/release/$channel"
    "$sparkle/bin/sign_update" --account "$account" --verify "$stage/release/$channel/appcast.xml"
done
mv "$stage/release" "$dest"
printf 'Upload the two github files to release v%s, or serve the lan directory on port 48179.\n' "$version"

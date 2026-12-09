#!/bin/bash
# Build and sign on this Mac, then publish the archive and both feeds together.
set -euo pipefail
if [[ $# -ne 2 || ! "$1" =~ ^[0-9]+([.][0-9]+){2}$ || ! "$2" =~ ^[1-9][0-9]*$ ]]; then
    echo "Usage: $0 VERSION BUILD" >&2
    exit 2
fi
version=$1
number=$2
repo=AdamMarciniak/quiet-organ
project="$(cd "$(dirname "$0")/.." && pwd)"
if [[ "$(gh api "repos/$repo" --jq '.permissions.push')" != true ]]; then
    echo "Sign in to gh with an account that can publish releases to $repo." >&2
    exit 1
fi

# Keep each run's artifacts together, including when the upload is interrupted.
mkdir -p "$project/build/releases"
run="$(mktemp -d "$project/build/releases/v$version-$number.XXXXXX")"
release="$run/release"
bash "$project/scripts/prepare-release.sh" "$version" "$number" "$release"
assets="$release/github"
printf 'Prepared release files in %s\n' "$assets"
gh release create "v$version" "$assets/Quiet-Organ-$version-$number.zip" "$assets/appcast-v2.xml" "$assets/appcast.xml" \
    --repo "$repo" --latest --title "Quiet Organ $version" --notes "Quiet Organ for Mac, build $number."

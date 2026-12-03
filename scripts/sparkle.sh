#!/bin/bash
# Fetch the pinned universal framework and the matching release-signing tools.
set -euo pipefail
cache="$(cd "$(dirname "$0")/.." && pwd)/build"
dest="$cache/sparkle-2.9.6"
if [[ ! -x "$dest/bin/generate_appcast" ]]; then
    mkdir -p "$cache"
    staging="$(mktemp -d "$cache/sparkle-download.XXXXXX")"
    trap 'rm -rf "$staging"' EXIT
    curl --fail --silent --show-error --location --retry 2 --proto '=https' \
        https://github.com/sparkle-project/Sparkle/releases/download/2.9.6/Sparkle-2.9.6.tar.xz -o "$staging/framework.tar.xz"
    (cd "$staging" && echo '52bf9e88cdd972fc0c81501377a880e90d47031bd8ca5462488f843e2609e192  framework.tar.xz' | shasum -a 256 -c - >&2)
    mkdir "$staging/framework"
    tar -xJf "$staging/framework.tar.xz" -C "$staging/framework"
    mv "$staging/framework" "$dest"
fi
printf '%s\n' "$dest"

#!/bin/bash
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
build_dir="${1:-$project_dir/build/tests}"
mkdir -p "$build_dir"
clang++ -std=c++17 -O3 -Wall -Wextra -Werror -pthread -I "$project_dir/src" \
  "$project_dir/src/engine.cpp" "$project_dir/src/wave.cpp" "$project_dir/tests/engine_tests.cpp" \
  -o "$build_dir/engine-tests"
"$build_dir/engine-tests" "$build_dir/test.wav" benchmark

# Exercise both ends of the Mac-to-Mac transfer without a second device.
clang++ -std=c++17 -O2 -fobjc-arc -Wall -Wextra -Werror -pthread -I "$project_dir/src" \
  "$project_dir/src/LibraryWire.mm" "$project_dir/src/manifest.mm" "$project_dir/src/engine.cpp" \
  "$project_dir/src/wave.cpp" "$project_dir/tests/library_transfer_tests.mm" -framework Foundation \
  -o "$build_dir/library-transfer-tests"
transfer_fixture="$(mktemp -d "$build_dir/transfer.XXXXXX")"
trap 'rm -rf "$transfer_fixture"' EXIT
"$build_dir/library-transfer-tests" "$transfer_fixture"

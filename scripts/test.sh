#!/bin/bash
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
build_dir="${1:-$project_dir/build/tests}"
mkdir -p "$build_dir"
clang++ -std=c++17 -O3 -Wall -Wextra -Werror -pthread -I "$project_dir/src" \
  "$project_dir/src/engine.cpp" "$project_dir/src/wave.cpp" "$project_dir/tests/engine_tests.cpp" \
  -o "$build_dir/engine-tests"
"$build_dir/engine-tests" "$build_dir/test.wav" benchmark

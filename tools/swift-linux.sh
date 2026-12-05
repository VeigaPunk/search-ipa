#!/usr/bin/env bash
# Builds and tests the SearchCore package on Linux in the official Swift container (no Xcode needed).
#
#   bash tools/swift-linux.sh test                      # whole package
#   ONLY=Brave bash tools/swift-linux.sh test           # foundation files + one area only
#
# ONLY=<Area> builds a copy holding the top-level Sources/SearchCore/*.swift (shared foundation),
# Sources/SearchCore/<Area>/, Tests/SearchCoreTests/{Support,<Area>}/ and Fixtures/<Area>/, so one
# area's work in progress cannot break another's build. Extra arguments go to `swift <cmd>`
# (e.g. `--filter BraveBackendTests`). Run it as `bash tools/swift-linux.sh`, not `./tools/...`.
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
only="${ONLY:-}"
name="${only:-all}"
root="/fast/scratch/search-ipa/swift-linux/$name"
mkdir -p "$root/build"
cmd="${1:-test}"
shift || true

if [[ -n "$only" ]]; then
  src="$root/pkg"
  rm -rf "$src"
  mkdir -p "$src/Sources/SearchCore" "$src/Tests/SearchCoreTests/Fixtures"
  cp "$repo/SearchCore/Package.swift" "$src/"
  cp "$repo"/SearchCore/Sources/SearchCore/*.swift "$src/Sources/SearchCore/"
  [[ -d "$repo/SearchCore/Sources/SearchCore/$only" ]] && cp -r "$repo/SearchCore/Sources/SearchCore/$only" "$src/Sources/SearchCore/"
  cp "$repo"/SearchCore/Tests/SearchCoreTests/*.swift "$src/Tests/SearchCoreTests/" 2>/dev/null || true
  cp -r "$repo/SearchCore/Tests/SearchCoreTests/Support" "$src/Tests/SearchCoreTests/"
  [[ -d "$repo/SearchCore/Tests/SearchCoreTests/$only" ]] && cp -r "$repo/SearchCore/Tests/SearchCoreTests/$only" "$src/Tests/SearchCoreTests/"
  [[ -d "$repo/SearchCore/Tests/SearchCoreTests/Fixtures/$only" ]] && cp -r "$repo/SearchCore/Tests/SearchCoreTests/Fixtures/$only" "$src/Tests/SearchCoreTests/Fixtures/"
  touch "$src/Tests/SearchCoreTests/Fixtures/.keep"
else
  src="$repo/SearchCore"
fi

exec sudo podman run --rm --network=none \
  -v "$src:/src:ro,z" -v "$root/build:/build:z" -w /src \
  docker.io/library/swift:6.2-noble \
  swift "$cmd" --scratch-path /build "$@"

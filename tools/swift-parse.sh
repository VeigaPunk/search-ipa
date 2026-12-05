#!/usr/bin/env bash
# Syntax-checks the app and UI-test sources on Linux (parse only: SwiftUI/UIKit are not available
# here, so types are checked by CI on macOS). Run as `bash tools/swift-parse.sh`.
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
exec sudo podman run --rm --network=none -v "$repo:/src:ro,z" -w /src docker.io/library/swift:6.2-noble \
  bash -c 'status=0; while IFS= read -r f; do swiftc -frontend -parse "$f" || status=1; done < <(find App UITests -name "*.swift" | sort); exit $status'

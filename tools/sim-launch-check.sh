#!/usr/bin/env bash
# Launches an installed app in a booted Simulator with `simctl launch`, checks that its process is
# still alive after a few seconds, screenshots it, then terminates it.
#
#   tools/sim-launch-check.sh <udid> <bundle-id> <out-dir> <label>
#
# Writes <out-dir>/launch.json, <out-dir>/app-stdout-<label>.log, app-stderr-<label>.log and
# <out-dir>/screenshots/00-simctl-launch-<label>.png. Fails when the app does not launch or exits.
set -euo pipefail

if [ "$#" -ne 4 ]; then
  echo "usage: $0 <udid> <bundle-id> <out-dir> <label>" >&2
  exit 2
fi
udid=$1
bundle_id=$2
out=$3
label=$4
settle=8

container=$(xcrun simctl get_app_container "$udid" "$bundle_id" app)
plist="$container/Info.plist"
echo "installed: $bundle_id at $container"
for key in CFBundleIdentifier CFBundleExecutable CFBundleShortVersionString CFBundleVersion CFBundleSupportedPlatforms; do
  printf '  %s = %s\n' "$key" "$(plutil -extract "$key" json -o - "$plist" 2>/dev/null || echo '?')"
done
executable=$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "$plist")
exe_sha=$(shasum -a 256 "$container/$executable" | cut -d' ' -f1)
echo "  installed executable sha256 = $exe_sha"

xcrun simctl terminate "$udid" "$bundle_id" 2>/dev/null || true
launched=$(xcrun simctl launch --stdout="$out/app-stdout-$label.log" --stderr="$out/app-stderr-$label.log" "$udid" "$bundle_id")
echo "$launched"
pid=${launched##*: }
case "$pid" in ''|*[!0-9]*) echo "error: simctl launch printed no pid" >&2; exit 1 ;; esac

sleep "$settle"
alive=false
# Simulator apps are host processes.
if ps -p "$pid" -o pid=,comm= ; then alive=true; fi
mkdir -p "$out/screenshots"
xcrun simctl io "$udid" screenshot "$out/screenshots/00-simctl-launch-$label.png"

LABEL=$label BUNDLE_ID=$bundle_id PID=$pid ALIVE=$alive SETTLE=$settle EXE_SHA=$exe_sha \
python3 - "$out/launch.json" <<'PY'
import json, os, sys
e = os.environ
json.dump({
    "binary": e["LABEL"],
    "bundle_id": e["BUNDLE_ID"],
    "pid": int(e["PID"]),
    "alive_after_seconds": int(e["SETTLE"]),
    "alive": e["ALIVE"] == "true",
    "installed_executable_sha256": e["EXE_SHA"],
}, open(sys.argv[1], "w"), indent=2)
PY

xcrun simctl terminate "$udid" "$bundle_id" 2>/dev/null || true
if [ "$alive" != true ]; then
  echo "error: $bundle_id (pid $pid) exited within $settle s of launch" >&2
  exit 1
fi
echo "launched: $bundle_id pid $pid, still running after $settle s"

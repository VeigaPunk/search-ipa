#!/usr/bin/env bash
# Turns a released device IPA into an app the iOS Simulator installs (macOS, Apple Silicon, Xcode).
#
#   tools/ipa-to-simulator.sh <search.ipa> <work-dir> <new-bundle-id>
#
# The published binary is kept; only what the Simulator checks is changed, the way the arm64-to-sim
# technique and sideloading tools do it:
#   1. every Mach-O in the bundle: signature removed, LC_BUILD_VERSION platform IOS → IOSSIMULATOR
#      (same minimum OS and SDK, `vtool -set-build-version iossim … -replace`); arm64 only;
#   2. Info.plist: CFBundleIdentifier → <new-bundle-id> (so `xcodebuild test` installing the Debug app
#      under the original id cannot overwrite it), CFBundleSupportedPlatforms → iPhoneSimulator,
#      DTPlatformName/DTSDKName → the simulator ones;
#   3. the main executable gets the entitlement sections the Simulator reads instead of the signature
#      (`__TEXT,__entitlements` / `__ents_der`, as Xcode links them into every simulator app), with
#      just `application-identifier` = FAKETEAMID.<new-bundle-id>, Xcode's value for a team-less
#      simulator build (tools/macho-sim-entitlements.py; code untouched). Without it the Keychain
#      refuses the app with -34018. A sideloader signs the same entitlement into a device signature;
#   4. ad-hoc signature (`codesign --sign -`), nested code first, no entitlements in the signature.
#
# Writes <work-dir>/Payload/<App>.app and <work-dir>/retarget.json (what was changed, hashes before
# and after) and prints the app path as its last line.
set -euo pipefail

if [ "$#" -ne 3 ]; then
  echo "usage: $0 <app.ipa> <work-dir> <new-bundle-id>" >&2
  exit 2
fi
ipa=$1
work=$2
new_id=$3

rm -rf "$work"
mkdir -p "$work"
ditto -x -k "$ipa" "$work"
apps=("$work"/Payload/*.app)
[ "${#apps[@]}" -eq 1 ] && [ -d "${apps[0]}" ] || { echo "error: expected one Payload/*.app in $ipa" >&2; exit 1; }
app=${apps[0]}
plist="$app/Info.plist"
pb() { /usr/libexec/PlistBuddy -c "$1" "$plist"; }

old_id=$(pb "Print :CFBundleIdentifier")
executable=$(pb "Print :CFBundleExecutable")
main="$app/$executable"
test -f "$main"
exe_sha_before=$(shasum -a 256 "$main" | cut -d' ' -f1)

# Every Mach-O file in the bundle (main executable, frameworks, dylibs, extensions).
machos=()
while IFS= read -r -d '' f; do
  if file -b "$f" | grep -q '^Mach-O'; then machos+=("$f"); fi
done < <(find "$app" -type f -print0)
echo "Mach-O files: ${#machos[@]}"

retargeted=()
for f in "${machos[@]}"; do
  rel=${f#"$app"/}
  archs=$(lipo -archs "$f")
  echo "== $rel ($archs)"
  case " $archs " in *" arm64 "*) ;; *) echo "error: $rel has no arm64 slice" >&2; exit 1 ;; esac
  if [ "$archs" != "arm64" ]; then lipo "$f" -thin arm64 -output "$f.thin" && mv "$f.thin" "$f"; fi
  build=$(xcrun vtool -arch arm64 -show-build "$f")
  echo "$build" | sed 's/^/   before: /'
  platform=$(echo "$build" | awk '$1 == "platform" { print $2; exit }')
  minos=$(echo "$build" | awk '$1 == "minos" { print $2; exit }')
  sdk=$(echo "$build" | awk '$1 == "sdk" { print $2; exit }')
  case "$platform" in
    IOS) ;;
    IOSSIMULATOR) echo "   already a simulator binary"; continue ;;
    *) echo "error: $rel: platform '${platform:-none}' is not IOS (no LC_BUILD_VERSION?)" >&2; exit 1 ;;
  esac
  [ "$sdk" = "n/a" ] && sdk=$minos
  codesign --remove-signature "$f" 2>/dev/null || true
  xcrun vtool -arch arm64 -set-build-version iossim "$minos" "$sdk" -replace -output "$f.sim" "$f"
  mv "$f.sim" "$f"
  after=$(xcrun vtool -arch arm64 -show-build "$f")
  echo "$after" | sed 's/^/   after:  /'
  echo "$after" | grep -Eq '^ *platform +IOSSIMULATOR *$' || { echo "error: $rel was not retargeted" >&2; exit 1; }
  retargeted+=("$rel:$minos:$sdk")
done
[ "${#retargeted[@]}" -gt 0 ] || { echo "error: nothing was retargeted" >&2; exit 1; }

sim_sdk=$(xcrun --sdk iphonesimulator --show-sdk-version)
old_platforms=$(plutil -extract CFBundleSupportedPlatforms json -o - "$plist" 2>/dev/null || echo "")
old_dt_platform=$(pb "Print :DTPlatformName" 2>/dev/null || echo "")
pb "Set :CFBundleIdentifier $new_id"
pb "Delete :CFBundleSupportedPlatforms" 2>/dev/null || true
pb "Add :CFBundleSupportedPlatforms array"
pb "Add :CFBundleSupportedPlatforms:0 string iPhoneSimulator"
pb "Delete :DTPlatformName" 2>/dev/null || true
pb "Add :DTPlatformName string iphonesimulator"
pb "Delete :DTSDKName" 2>/dev/null || true
pb "Add :DTSDKName string iphonesimulator$sim_sdk"
plutil -lint "$plist"

# Simulator entitlements of the main executable (see 3. above).
app_identifier="FAKETEAMID.$new_id"
cat > "$work/sim-entitlements.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>application-identifier</key>
	<string>$app_identifier</string>
</dict>
</plist>
PLIST
plutil -lint "$work/sim-entitlements.plist"
derq query -f xml -i "$work/sim-entitlements.plist" -o "$work/sim-entitlements.der" --raw
python3 "$(dirname "$0")/macho-sim-entitlements.py" "$main" "$work/sim-entitlements.plist" "$work/sim-entitlements.der"

# A sideloader drops the old signature and profile; so does this.
rm -rf "$app/_CodeSignature" "$app/embedded.mobileprovision"
# Nested bundles and loose dylibs first (deepest path first), then the app itself.
while IFS= read -r nested; do
  codesign --force --sign - --timestamp=none "$nested"
done < <(find "$app" -mindepth 1 \( -name '*.framework' -o -name '*.appex' -o -name '*.dylib' \) -print | awk '{ print length, $0 }' | sort -rn | cut -d' ' -f2-)
codesign --force --sign - --timestamp=none "$app"
codesign --verify --deep --strict "$app"
codesign -dvv "$app" 2>&1 | sed -n '1,8p'
exe_sha_after=$(shasum -a 256 "$main" | cut -d' ' -f1)

OLD_ID=$old_id NEW_ID=$new_id EXE=$executable SHA_BEFORE=$exe_sha_before SHA_AFTER=$exe_sha_after \
OLD_PLATFORMS=$old_platforms OLD_DT=$old_dt_platform SIM_SDK=$sim_sdk RETARGETED="${retargeted[*]}" APP_IDENTIFIER=$app_identifier \
python3 - "$work/retarget.json" <<'PY'
import json, os, sys
env = os.environ
json.dump({
    "bundle_id_original": env["OLD_ID"],
    "bundle_id_installed": env["NEW_ID"],
    "executable": env["EXE"],
    "executable_sha256_published": env["SHA_BEFORE"],
    "executable_sha256_retargeted": env["SHA_AFTER"],
    "supported_platforms_original": env["OLD_PLATFORMS"],
    "dt_platform_original": env["OLD_DT"],
    "simulator_sdk": env["SIM_SDK"],
    "retargeted_machos": [
        dict(zip(("path", "minos", "sdk"), item.split(":"))) for item in env["RETARGETED"].split()
    ],
    "simulator_entitlements": {"application-identifier": env["APP_IDENTIFIER"],
                               "where": "__TEXT,__entitlements and __TEXT,__ents_der of the main executable"},
    "signature": "ad-hoc (codesign --sign -), no entitlements in the signature",
}, open(sys.argv[1], "w"), indent=2)
PY
cat "$work/retarget.json"
echo
echo "$app"

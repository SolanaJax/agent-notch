#!/bin/zsh
set -euo pipefail

script_dir=${0:A:h}
project_dir=${script_dir:h}
build_dir="$project_dir/.build/release"
app_dir="$project_dir/dist/AgentNotch.app"

cd "$project_dir"
# Build against the newest available SDK. The deployment target stays macOS 14
# (Package.swift); an SDK older than 26 only drops the real Liquid Glass path,
# which the views already guard with `#available`.
if [[ -z ${SDKROOT:-} ]]; then
  sdk_root=$(/usr/bin/xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)
  if [[ -z $sdk_root || ! -d $sdk_root ]]; then
    sdk_root=$(print -l /Library/Developer/CommandLineTools/SDKs/MacOSX*.sdk(N) | sort -V | tail -1)
  fi
  [[ -n $sdk_root ]] && export SDKROOT=$sdk_root
fi
if [[ -n ${SDKROOT:-} ]]; then
  sdk_version=$(/usr/bin/plutil -extract Version raw "$SDKROOT/SDKSettings.plist" 2>/dev/null || echo 0)
  if (( ${sdk_version%%.*} < 26 )); then
    echo "note: SDK $sdk_version predates macOS 26; the surfaces use the material fallback instead of Liquid Glass." >&2
  fi
fi
export CLANG_MODULE_CACHE_PATH="$project_dir/.build/clang-module-cache"
swift build -c release --disable-sandbox
mkdir -p "$app_dir/Contents/MacOS"
mkdir -p "$app_dir/Contents/Resources"
mkdir -p "$app_dir/Contents/Helpers"
cp "$build_dir/AgentNotch" "$app_dir/Contents/MacOS/AgentNotch"
# The helper Claude Code runs for the opt-in status line and lifecycle events. It is
# nested code, so each branch below signs it with the same identity before the app.
helper="$app_dir/Contents/Helpers/agentnotch-bridge"
cp "$build_dir/agentnotch-bridge" "$helper"
cp "$project_dir/App/Info.plist" "$app_dir/Contents/Info.plist"
[[ -f "$project_dir/App/AppIcon.icns" ]] && cp "$project_dir/App/AppIcon.icns" "$app_dir/Contents/Resources/AppIcon.icns"
plutil -lint "$app_dir/Contents/Info.plist"
# Prefer the stable local identity from setup-signing.sh. Ad-hoc signing ties the
# Accessibility grant to the binary hash, so it breaks on every rebuild.
identity="AgentNotch Local Signing"
keychain="agentnotch-signing.keychain"
pass_file="$HOME/.config/agentnotch/signing.pass"

# An identity issued by Apple carries a Team ID, which the keychain's partition
# list uses to recognise the app across rebuilds. The local self-signed identity
# has none, so the keychain falls back to the hash of the exact binary and every
# rebuild costs one dialog per login. See docs/signing.md.
# `|| true`: with no such identity grep exits 1, and under errexit+pipefail that
# would abort the build after the binary is copied but before it is signed.
# AGENTNOTCH_SIGN_IDENTITY pins the identity on a Mac with several teams; otherwise
# the first Apple-issued one is used.
apple_identity=${AGENTNOTCH_SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null \
  | grep -oE '"(Developer ID Application|Apple Development): [^"]+"' | head -1 | tr -d '"' || true)}
if [[ $apple_identity == "Developer ID Application:"* ]]; then
  # Notarisation requires the hardened runtime and a secure timestamp. The
  # entitlement keeps terminal tab selection (Apple Events) working under it.
  codesign --force --timestamp --options runtime --sign "$apple_identity" "$helper"
  codesign --force --timestamp --options runtime \
    --entitlements "$project_dir/App/Entitlements.plist" --sign "$apple_identity" "$app_dir"
  echo "Signed with \"$apple_identity\", hardened runtime on: ready for notarytool."
elif [[ -n $apple_identity ]]; then
  codesign --force --sign "$apple_identity" "$helper"
  codesign --force --sign "$apple_identity" "$app_dir"
  echo "Signed with \"$apple_identity\": its Team ID keeps keychain grants across rebuilds."
elif [[ -f $pass_file ]] && security find-certificate -c "$identity" "$keychain" >/dev/null 2>&1; then
  security unlock-keychain -p "$(<"$pass_file")" "$keychain"
  codesign --force --sign "$identity" --keychain "$keychain" "$helper"
  codesign --force --sign "$identity" --keychain "$keychain" "$app_dir"
  echo "note: local identity has no Team ID; token reads fall back to /usr/bin/security, silently." >&2
elif command -v codesign >/dev/null; then
  codesign --force --sign - "$helper"
  codesign --force --sign - "$app_dir"
  echo "note: ad-hoc signed, so this build invalidates the Accessibility grant." >&2
  echo "      run ./scripts/setup-signing.sh once to make the grant stick." >&2
fi
echo "Built $app_dir"
codesign -d -r- "$app_dir" 2>&1 | sed -n 's/^# *designated/designated/p'

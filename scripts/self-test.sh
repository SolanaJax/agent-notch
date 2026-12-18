#!/bin/zsh
set -euo pipefail

# Builds and runs the framework-free checks against Tests/Fixtures. Needs only the
# Command Line Tools. The SDK selection mirrors build-app.sh.
script_dir=${0:A:h}
project_dir=${script_dir:h}
cd "$project_dir"

if [[ -z ${SDKROOT:-} ]]; then
  sdk_root=$(/usr/bin/xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)
  if [[ -z $sdk_root || ! -d $sdk_root ]]; then
    sdk_root=$(print -l /Library/Developer/CommandLineTools/SDKs/MacOSX*.sdk(N) | sort -V | tail -1)
  fi
  [[ -n $sdk_root ]] && export SDKROOT=$sdk_root
fi
export CLANG_MODULE_CACHE_PATH="$project_dir/.build/clang-module-cache"
# The bridge checks run the built helper, so it is built first, into the same folder.
swift build --disable-sandbox --product agentnotch-bridge
swift run --disable-sandbox agentnotch-selftest "$project_dir/Tests/Fixtures"

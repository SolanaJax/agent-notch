#!/bin/zsh
set -euo pipefail
# Builds App/Icon-1024.png and App/AppIcon.icns.
#   ./scripts/make-icon.sh              uses App/Logo-source.png if present,
#                                       otherwise draws the built-in design
#   ./scripts/make-icon.sh logo.png     uses that artwork (any square size);
#                                       shaped art is fitted, full-bleed art masked
# Extra flags (--fit, --mask) pass through to the renderer.
script_dir=${0:A:h}
project_dir=${script_dir:h}
cd "$project_dir"
mkdir -p .build App/AppIcon.iconset
swiftc -O -o .build/make-icon scripts/make-icon.swift
source=${1:-}
[[ -z $source && -f App/Logo-source.png ]] && source=App/Logo-source.png
if [[ -n $source ]]; then
  .build/make-icon App/Icon-1024.png "${source:A}" "${@:2}"
else
  .build/make-icon App/Icon-1024.png
fi
for px in 16 32 128 256 512; do
  sips -z $px $px App/Icon-1024.png --out "App/AppIcon.iconset/icon_${px}x${px}.png" >/dev/null
  double=$((px * 2))
  sips -z $double $double App/Icon-1024.png --out "App/AppIcon.iconset/icon_${px}x${px}@2x.png" >/dev/null
done
iconutil -c icns App/AppIcon.iconset -o App/AppIcon.icns
rm -rf App/AppIcon.iconset
echo "Built App/AppIcon.icns"

#!/bin/zsh
# Regenerates icon/icon.png and icon/AppIcon.icns from make-icon.swift.
set -e
here=${0:A:h}
tmp=$(mktemp -d)
swift $here/make-icon.swift $here/icon.png
set=$tmp/AppIcon.iconset
mkdir -p $set
for s in 16 32 128 256 512; do
  sips -z $s $s $here/icon.png --out $set/icon_${s}x${s}.png >/dev/null
  sips -z $((s*2)) $((s*2)) $here/icon.png --out $set/icon_${s}x${s}@2x.png >/dev/null
done
iconutil -c icns $set -o $here/AppIcon.icns
rm -rf $tmp
echo "built $here/AppIcon.icns"

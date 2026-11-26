#!/bin/sh
# Builds dist/rclonesync.koplugin.zip with a top-level rclonesync.koplugin/ folder.
# Usage: tools/build-release.sh [version]   (checks that it matches _meta.lua)
set -eu
cd "$(dirname "$0")/.."
FILES="_meta.lua main.lua sync.sh install-rclone.sh README.md LICENSE"

META_VERSION=$(sed -n 's/^ *version = "\(.*\)",$/\1/p' _meta.lua)
if [ -n "${1:-}" ] && [ "${1#v}" != "$META_VERSION" ]; then
    echo "Version $1 does not match _meta.lua ($META_VERSION)" >&2
    exit 1
fi

rm -rf dist
mkdir -p dist/rclonesync.koplugin
cp $FILES dist/rclonesync.koplugin/
cd dist
if command -v zip >/dev/null 2>&1; then
    zip -qr rclonesync.koplugin.zip rclonesync.koplugin
else
    python3 -I -c 'import shutil; shutil.make_archive("rclonesync.koplugin", "zip", ".", "rclonesync.koplugin")'
fi
rm -rf rclonesync.koplugin
echo "Built dist/rclonesync.koplugin.zip (version $META_VERSION)"

#!/bin/sh
# Downloads the official rclone binary for this device into the rclone sync settings folder,
# where it survives plugin updates. The zip is checked against SHA256 hashes pinned below
# (copied from rclone's PGP-signed SHA256SUMS), so only the expected binary is ever installed.
# Usage: install-rclone.sh <state dir> [CA bundle]
# When done, writes "<exit code> <message>" to <state dir>/install.result.
VERSION=v1.76.0
STATE=$1
CA=$2
LOG=$STATE/install.log
WORK=$STATE/rclone-download

finish() {
    rm -rf "$WORK"
    echo "$1 $2" > "$STATE/install.result"
    exit "$1"
}

rm -f "$STATE/install.result"
exec > "$LOG" 2>&1

case $(uname -m) in
    armv7*|armv8l) ARCH=arm-v7 SHA=090e1e2ce0f2a27c6c5ad5b2a2f7bbf7570933f3523e8bf83cb25ee50115f885 ;;
    armv6*) ARCH=arm-v6 SHA=bcca617da41b3be618cc6af89680574d73d746a65a896975bc75e0622683c275 ;;
    aarch64|arm64) ARCH=arm64 SHA=ee169016675e23a69d77240565133ff7dbc9b33d16fa8f7053d4af39f1eaeb78 ;;
    x86_64|amd64) ARCH=amd64 SHA=b00f00b3266c3764413afe599d3ec316f6f43b3e0ea8a0bc1d186d2133e46df7 ;;
    i?86) ARCH=386 SHA=ac5a696aff30c2806475d7c9ae6bbb4eeda47067e5add32448bf33db54552a09 ;;
    *) echo "Unsupported CPU: $(uname -m)"; finish 2 "unsupported CPU $(uname -m)" ;;
esac

NAME=rclone-$VERSION-linux-$ARCH
URL=https://downloads.rclone.org/$VERSION/$NAME.zip
echo "Downloading $URL"
rm -rf "$WORK"
mkdir -p "$WORK" || finish 3 "cannot create $WORK"

if command -v curl >/dev/null 2>&1; then
    if [ -n "$CA" ] && [ -f "$CA" ]; then
        curl -fsSL --retry 2 --connect-timeout 20 --cacert "$CA" -o "$WORK/rclone.zip" "$URL"
    else
        curl -fsSL --retry 2 --connect-timeout 20 -o "$WORK/rclone.zip" "$URL"
    fi
elif command -v wget >/dev/null 2>&1; then
    wget -O "$WORK/rclone.zip" "$URL"
else
    finish 4 "neither curl nor wget found"
fi
[ -s "$WORK/rclone.zip" ] || finish 5 "download failed"

GOT=$(sha256sum "$WORK/rclone.zip" | cut -d' ' -f1)
echo "SHA256 $GOT"
[ "$GOT" = "$SHA" ] || finish 6 "checksum mismatch, nothing installed"

unzip -o -q "$WORK/rclone.zip" "$NAME/rclone" -d "$WORK" || finish 7 "unzip failed"
chmod 755 "$WORK/$NAME/rclone"
"$WORK/$NAME/rclone" version || finish 8 "the downloaded rclone does not run on this device"
mv -f "$WORK/$NAME/rclone" "$STATE/rclone" || finish 9 "cannot write $STATE/rclone"
finish 0 "rclone $VERSION ($ARCH) installed"

#!/bin/sh
# 升級 Linux（systemd）上以二進位安裝的 NetBird client（/usr/local/bin/netbird）。
# 順序：先下載並驗證，再停服務、換檔、啟動；任一步失敗就把舊檔換回去並重啟。
set -eu
BIN=/usr/local/bin/netbird
ARCH=$(uname -m | sed 's/x86_64/amd64/; s/aarch64/arm64/')
WORK=$(mktemp -d /tmp/nbup.XXXXXX)
trap 'rm -rf "$WORK"' EXIT

WANT=${1:-$(curl -fsSL https://api.github.com/repos/netbirdio/netbird/releases/latest \
  | grep -Eo '"tag_name": *"v[0-9]+\.[0-9]+\.[0-9]+"' | grep -Eo '[0-9]+\.[0-9]+\.[0-9]+')}
HAVE=$($BIN version 2>/dev/null || echo unknown)
[ -n "$WANT" ] || { echo "取不到最新版號"; exit 1; }
if [ "$WANT" = "$HAVE" ]; then echo "已是 $HAVE"; exit 0; fi
echo "$HAVE -> $WANT"

URL="https://github.com/netbirdio/netbird/releases/download/v${WANT}/netbird_${WANT}_linux_${ARCH}.tar.gz"
curl -fsSL -o "$WORK/nb.tgz" "$URL"
tar xzf "$WORK/nb.tgz" -C "$WORK" netbird
[ -s "$WORK/netbird" ] || { echo "壓縮檔裡沒有 netbird"; exit 1; }

sudo cp -f "$BIN" "$BIN.prev"
rollback() { echo "失敗，換回 $HAVE"; sudo cp -f "$BIN.prev" "$BIN"; sudo "$BIN" service start || true; }
sudo "$BIN" service stop
if ! { sudo cp -f "$WORK/netbird" "$BIN" && sudo chmod 755 "$BIN" && sudo "$BIN" service start; }; then
  rollback; exit 1
fi
sleep 5
NOW=$($BIN version)
if [ "$NOW" != "$WANT" ] || ! systemctl is-active -q netbird; then rollback; exit 1; fi
echo "完成：$NOW（舊版留在 $BIN.prev）"
$BIN status | grep -E 'Management|Signal'

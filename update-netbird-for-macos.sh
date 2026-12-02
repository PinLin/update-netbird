#!/usr/bin/env bash
# Usage: update-netbird-for-macos.sh [version]
# Upgrades NetBird from the official .pkg. Only the installer step runs under sudo.
set -euo pipefail
# 非登入的 ssh session 的 PATH 不含 /usr/local/bin，官方 pkg 的 netbird 連結就在那
PATH="$PATH:/usr/local/bin"

# Developer ID Installer: NetBird GmbH
EXPECTED_TEAM_ID="TA739QLA7A"
LOG=${NB_UPDATE_LOG:-/var/log/netbird-update.log}
RC="$LOG.rc"

die() { echo "error: $*"; exit 1; }
size() { { wc -c <"$1"; } 2>/dev/null || echo 0; }

# 子行程以 root 執行，內容以環境變數傳入；安裝會重啟 NetBird 而切斷 ssh，所以要脫離終端與 process group
CHILD='
umask 022
trap "" HUP PIPE
setrc() { echo "$NBUP_ID $1" >"$NBUP_RC.tmp" && mv -f "$NBUP_RC.tmp" "$NBUP_RC"; }
echo "$NBUP_ID $$" >"$NBUP_RC.pid"
# root 執行，不沿用呼叫者的 PATH
PATH=/usr/sbin:/usr/bin:/bin:/sbin:/usr/local/bin
if /usr/sbin/installer -target / -pkg "$NBUP_PKG" >>"$NBUP_LOG.installer" 2>&1; then
  sleep 5
  NOW=$(netbird version 2>/dev/null | head -n1 | awk "{print \$NF}" | sed "s/^v//" || true)
  if [ "$NOW" = "$NBUP_WANT" ]; then echo "done: netbird $NOW"; R=0
  else echo "error: version is ${NOW:-unknown}, want $NBUP_WANT"; R=1; fi
else
  tail -n 5 "$NBUP_LOG.installer"; echo "error: installer failed (see $NBUP_LOG.installer)"; R=1
fi
rm -rf "$NBUP_WORK"
setrc $R
'

ARCH=$(uname -m)
case "$ARCH" in
  arm64)  PKG_ARCH="darwin_arm64" ;;
  x86_64) PKG_ARCH="darwin_amd64" ;;
  *) die "unsupported arch $ARCH" ;;
esac

# Homebrew owns its own copy; installing the .pkg on top would make the two fight.
# Don't infer from the prefix: on Intel Macs /usr/local is also where the official .pkg installs.
NB_PATH=$(command -v netbird 2>/dev/null || true)
NB_REAL=""
# macOS readlink only gained -f in 12.3; resolve symlinks by hand so older systems still detect Cellar.
resolve_link() {
  local p=$1 t n=0
  while [[ -L "$p" && $n -lt 40 ]]; do
    t=$(readlink "$p") || break
    if [[ "$t" == /* ]]; then p=$t; else p="$(dirname "$p")/$t"; fi
    n=$((n + 1))
  done
  echo "$(cd -P "$(dirname "$p")" 2>/dev/null && pwd)/$(basename "$p")"
}
if [[ -n "$NB_PATH" ]]; then NB_REAL=$(resolve_link "$NB_PATH" 2>/dev/null || true); fi
if { command -v brew >/dev/null 2>&1 && brew list --formula netbird >/dev/null 2>&1; } \
   || [[ "$NB_REAL" == */Cellar/* ]]; then
  die "Homebrew-managed netbird, use: brew upgrade netbird"
fi

VERSION=${1:-}
VERSION=${VERSION#v}
if [[ -z "$VERSION" ]]; then
  VERSION=$(curl -fsSL https://api.github.com/repos/netbirdio/netbird/releases/latest 2>/dev/null \
    | sed -n 's/.*"tag_name": *"v\([^"]*\)".*/\1/p' || true)
  [[ -n "$VERSION" ]] || die "cannot get latest version"
fi
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "bad version: $VERSION"

CURRENT=""
if [[ -n "$NB_PATH" ]]; then
  CURRENT=$(netbird version 2>/dev/null | head -n1 | awk '{print $NF}' | sed 's/^v//' || true)
fi
HAVE=${CURRENT:-none}

if [[ "$CURRENT" == "$VERSION" ]]; then
  echo "netbird $HAVE is up to date"
  exit 0
fi
echo "netbird $HAVE -> $VERSION"

PKG="netbird_${VERSION}_${PKG_ARCH}.pkg"
URL="https://github.com/netbirdio/netbird/releases/download/v${VERSION}/${PKG}"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/nbup.XXXXXX")
HANDED=0
trap '[[ "$HANDED" == 1 ]] || rm -rf "$WORK"' EXIT
DEST="$WORK/$PKG"

curl -fsSL -o "$DEST" "$URL" || die "download failed: $PKG"

# --check-signature fails on unsigned or tampered packages; the Team ID pin
# additionally rejects a validly signed package from anyone else.
SIG=$(pkgutil --check-signature "$DEST" 2>&1) || die "signature check failed"
# Only the leaf certificate (entry 1) counts; a Team ID further up the chain proves nothing.
LEAF=$(grep -E '^[[:space:]]*1\. ' <<<"$SIG" | head -n1 || true)
grep -Eq "Developer ID Installer: .*\(${EXPECTED_TEAM_ID}\)$" <<<"$LEAF" || die "package not signed by Team ID $EXPECTED_TEAM_ID"
echo "verified signature"

# rc 帶本次 id，才不會把 /var/log 裡 root 擁有的舊 rc 當成這次的結果
ID="$$.$(date +%s)"
START=$(size "$LOG")
HANDED=1
echo "log: $LOG"
sudo env NBUP_ID="$ID" NBUP_PKG="$DEST" NBUP_WORK="$WORK" NBUP_WANT="$VERSION" NBUP_LOG="$LOG" NBUP_RC="$RC" NBUP_CHILD="$CHILD" \
  sh -c 'umask 022; if command -v perl >/dev/null 2>&1; then
           perl -MPOSIX -e "POSIX::setsid(); exec @ARGV" nohup sh -c "$NBUP_CHILD" </dev/null >>"$NBUP_LOG" 2>&1 &
         else
           nohup sh -c "$NBUP_CHILD" </dev/null >>"$NBUP_LOG" 2>&1 &
         fi' || { HANDED=0; die "sudo failed"; }

# 前景只轉印記錄並讀 rc；被殺也不影響背景安裝
WAITED=0
while :; do
  END=$(size "$LOG")
  if [[ "$END" -gt "$START" ]]; then tail -c +"$((START + 1))" "$LOG"; START=$END; fi
  RID=""; RCODE=1
  { read -r RID RCODE <"$RC"; } 2>/dev/null || true
  [[ "$RID" == "$ID" ]] && break
  WAITED=$((WAITED + 1))
  # 背景行程是 root，kill -0 會被拒，改用 ps 判斷存活
  PID=""; { read -r PID_ID PID <"$RC.pid"; } 2>/dev/null || true
  if [[ "${PID_ID:-}" == "$ID" ]]; then
    ps -p "$PID" >/dev/null 2>&1 || { sleep 1; { read -r RID RCODE <"$RC"; } 2>/dev/null || true; [[ "$RID" == "$ID" ]] && break; die "background install died, see $LOG"; }
  elif [[ "$WAITED" -gt 15 ]]; then
    die "background install did not start, see $LOG"
  fi
  [[ "$WAITED" -le 900 ]] || die "timed out, install may still run, see $LOG"
  sleep 1
done
END=$(size "$LOG")
if [[ "$END" -gt "$START" ]]; then tail -c +"$((START + 1))" "$LOG"; fi
exit "$RCODE"

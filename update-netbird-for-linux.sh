#!/bin/sh
# Usage: update-netbird-for-linux.sh [version]
# Upgrades the binary-installed NetBird client (/usr/local/bin/netbird) on systemd hosts.
# 前景檢查、下載、驗證；停服務、換檔、啟動、驗證交給脫離終端的子行程，失敗就換回舊檔。
set -eu
BIN=${NB_BIN:-/usr/local/bin/netbird}
LOG=${NB_UPDATE_LOG:-/var/log/netbird-update.log}
RC="$LOG.rc"
for D in /run /var/lock; do [ -d "$D" ] && break; done
LOCK=${NB_UPDATE_LOCK:-$D/netbird-update.lock}
SELF=$(cd "$(dirname "$0")" && pwd)/$(basename "$0")

setrc() { echo "$1" >"$RC.tmp" && mv -f "$RC.tmp" "$RC"; } # 先寫暫存再 mv，避免父行程讀到空檔

# 停服務會切斷經 VPN 的 ssh；子行程不能被 SIGHUP／SIGPIPE 帶走，否則中途死掉就沒人 rollback
swap_phase() {
  [ "$(id -u)" -eq 0 ] || { echo "error: root required"; exit 1; }
  WORK=${NBUP_WORK:?}; HAVE=${NBUP_HAVE:?}; WANT=${NBUP_WANT:?}
  STOPPED=0; KEEP=0
  echo $$ >"$LOCK/pid" # 鎖交棒給這個行程；父行程據此判斷子行程是否還活著
  # dash 被 SIGTERM／SIGINT 殺掉時不會跑 EXIT trap，所以訊號要另外接
  trap '[ -f "$RC" ] || setrc 1; [ "$KEEP" = 1 ] || rm -rf "$WORK"; rm -rf "$LOCK"' EXIT
  trap on_signal HUP INT TERM

  put() { # 原子換檔：同一檔案系統內 mv 才不會留下半截檔
    if cp -f "$1" "$BIN.new" && chmod 755 "$BIN.new" && mv -f "$BIN.new" "$BIN"; then return 0; fi
    rm -f "$BIN.new"; return 1
  }
  rollback() {
    trap '' HUP INT TERM
    echo "error: $1"
    echo "rolling back to $HAVE"
    BAD=0
    "$BIN" service stop || true
    if ! put "$WORK/old"; then
      # 唯一的舊檔在 $WORK，不能讓 EXIT trap 刪掉
      if cp -f "$WORK/old" "$BIN.old"; then OLD=$BIN.old; else OLD=$WORK/old; KEEP=1; fi
      BAD=1
      echo "rollback failed: cp -f $OLD $BIN && chmod 755 $BIN && $BIN service start"
    fi
    "$BIN" service start || true
    sleep 5
    BACK=$("$BIN" version 2>/dev/null) || BACK=unknown
    if [ "$BACK" = "$HAVE" ] && systemctl is-active -q netbird; then
      [ "$BAD" = 1 ] || echo "rolled back to $BACK"
    elif [ "$BAD" = 0 ]; then
      echo "rollback failed: systemctl status netbird (version $BACK)"
    fi
    setrc 1; exit 1
  }
  on_signal() {
    trap '' HUP INT TERM
    if [ "$STOPPED" = 1 ]; then rollback "terminated"; fi
    echo "error: terminated"
    setrc 1; exit 1
  }

  set +e
  STOPPED=1
  "$BIN" service stop && put "$WORK/netbird" && "$BIN" service start || rollback "swap failed"
  sleep 5
  NOW=$("$BIN" version 2>/dev/null) || NOW=unknown
  if [ "$NOW" != "$WANT" ]; then rollback "version is $NOW"; fi
  if ! systemctl is-active -q netbird; then rollback "service not active"; fi
  trap '' HUP INT TERM
  echo "done: netbird $NOW"
  setrc 0; exit 0
}

if [ "${NBUP_PHASE:-}" = swap ]; then swap_phase; fi

case $(uname -m) in
  x86_64)        ARCH=amd64 ;;
  aarch64|arm64) ARCH=arm64 ;;
  i386|i686)     ARCH=386 ;;
  armv6l|armv7l) ARCH=armv6 ;; # 官方只發 armv6 版，armv7 可直接執行
  *) echo "error: unsupported arch $(uname -m)"; exit 1 ;;
esac

[ -x "$BIN" ] || { echo "error: $BIN not found (binary installs only)"; exit 1; }
# 套件管理工具裝的 netbird 若被這支腳本換掉，下次 apt/dnf 更新會互相打架
OTHER=$(command -v netbird 2>/dev/null || true)
if [ -e /usr/bin/netbird ] || { [ -n "$OTHER" ] && [ "$OTHER" != "$BIN" ]; }; then
  echo "error: package-managed netbird (${OTHER:-/usr/bin/netbird}), use the package manager"
  exit 1
fi
command -v sha256sum >/dev/null 2>&1 || { echo "error: sha256sum not found"; exit 1; }

WANT=${1:-}
WANT=${WANT#v}
if [ -z "$WANT" ]; then
  WANT=$(curl -fsSL https://api.github.com/repos/netbirdio/netbird/releases/latest 2>/dev/null \
    | grep -Eo '"tag_name": *"v[0-9]+\.[0-9]+\.[0-9]+"' | grep -Eo '[0-9]+\.[0-9]+\.[0-9]+' || true)
fi
case $WANT in
  *[!0-9.]*|.*|*.|*..*) echo "error: bad version: $WANT"; exit 1 ;;
  [0-9]*.[0-9]*.[0-9]*) ;;
  "") echo "error: cannot get latest version"; exit 1 ;;
  *) echo "error: bad version: $WANT"; exit 1 ;;
esac
HAVE=$("$BIN" version 2>/dev/null) || HAVE=unknown
if [ "$WANT" = "$HAVE" ]; then echo "netbird $HAVE is up to date"; exit 0; fi
[ -n "${NBUP_ELEVATED:-}" ] || echo "netbird $HAVE -> $WANT"

# 要換檔才需要 root；已是最新版就不必輸入密碼
if [ "$(id -u)" -ne 0 ]; then
  command -v sudo >/dev/null 2>&1 || { echo "error: sudo not found"; exit 1; }
  exec sudo env NBUP_ELEVATED=1 NB_BIN="$BIN" NB_UPDATE_LOG="$LOG" NB_UPDATE_LOCK="$LOCK" sh "$SELF" "$WANT"
fi

# 鎖的持有者行程已不在就視為殘留；pid 檔還沒寫出來時一律當作有人持有
if ! mkdir "$LOCK" 2>/dev/null; then
  HOLDER=$(cat "$LOCK/pid" 2>/dev/null || true)
  if [ -n "$HOLDER" ] && ! kill -0 "$HOLDER" 2>/dev/null; then
    rm -rf "$LOCK"
    mkdir "$LOCK" 2>/dev/null || { echo "error: another update is running"; exit 1; }
  else
    echo "error: another update is running (pid ${HOLDER:-unknown}), see $LOG"
    exit 1
  fi
fi
echo $$ >"$LOCK/pid"
HANDED=0
WORK=
trap '[ "$HANDED" = 1 ] || { [ -z "$WORK" ] || rm -rf "$WORK"; rm -rf "$LOCK"; }' EXIT
trap 'exit 1' HUP INT TERM

WORK=$(mktemp -d /tmp/nbup.XXXXXX)

BASE="https://github.com/netbirdio/netbird/releases/download/v${WANT}"
FILE="netbird_${WANT}_linux_${ARCH}.tar.gz"
curl -fsSL -o "$WORK/nb.tgz" "$BASE/$FILE" || { echo "error: download failed: $FILE"; exit 1; }
curl -fsSL -o "$WORK/sums.txt" "$BASE/netbird_${WANT}_checksums.txt" || { echo "error: checksums download failed"; exit 1; }
EXPECT=$(awk -v f="$FILE" '$2 == f { print $1 }' "$WORK/sums.txt")
[ -n "$EXPECT" ] || { echo "error: no checksum for $FILE"; exit 1; }
ACTUAL=$(sha256sum "$WORK/nb.tgz" | awk '{ print $1 }')
[ "$EXPECT" = "$ACTUAL" ] || { echo "error: sha256 mismatch"; exit 1; }
echo "verified sha256"
tar xzf "$WORK/nb.tgz" -C "$WORK" netbird
[ -s "$WORK/netbird" ] || { echo "error: no netbird in archive"; exit 1; }

# rollback 用的舊檔；.prev 只在舊版本身正常時才更新，免得把壞版存成 prev
cp -f "$BIN" "$WORK/old"
if [ "$HAVE" != unknown ]; then cp -f "$BIN" "$BIN.prev.new" && mv -f "$BIN.prev.new" "$BIN.prev"; fi

rm -f "$RC"
: >>"$LOG"
START=$(wc -c <"$LOG")
HANDED=1
echo "log: $LOG"
export NBUP_PHASE=swap NBUP_WORK="$WORK" NBUP_HAVE="$HAVE" NBUP_WANT="$WANT" NB_BIN="$BIN" NB_UPDATE_LOG="$LOG"
UNIT=netbird-update-$(date +%Y%m%d%H%M%S)
# 在 netbird 自己的 SSH server 裡執行時，ssh 行程屬於 netbird.service 的 cgroup，停服務會連背景行程一起殺；
# systemd-run 把它放進獨立的 unit。起不來才退回 setsid／nohup
if ! { command -v systemd-run >/dev/null 2>&1 \
   && systemd-run --collect --unit="$UNIT" \
     env NBUP_PHASE=swap NBUP_WORK="$WORK" NBUP_HAVE="$HAVE" NBUP_WANT="$WANT" NB_BIN="$BIN" \
         NB_UPDATE_LOG="$LOG" NB_UPDATE_LOCK="$LOCK" \
     sh -c 'exec sh "$0" </dev/null >>"$1" 2>&1' "$SELF" "$LOG" >/dev/null 2>&1; }; then
  export NBUP_PHASE=swap NBUP_WORK="$WORK" NBUP_HAVE="$HAVE" NBUP_WANT="$WANT" NB_BIN="$BIN" NB_UPDATE_LOG="$LOG" NB_UPDATE_LOCK="$LOCK"
  if command -v setsid >/dev/null 2>&1; then
    nohup setsid sh "$SELF" </dev/null >>"$LOG" 2>&1 &
  else
    nohup sh "$SELF" </dev/null >>"$LOG" 2>&1 &
  fi
fi

# 父行程只負責轉印記錄；被殺也不影響子行程
WAITED=0
while :; do
  END=$(wc -c <"$LOG")
  if [ "$END" -gt "$START" ]; then tail -c +"$((START + 1))" "$LOG"; START=$END; fi
  [ -f "$RC" ] && break
  CPID=$(cat "$LOCK/pid" 2>/dev/null || true)
  if [ "$CPID" = "$$" ]; then
    if [ "$WAITED" -ge 15 ]; then
      echo "error: background job did not start, see $LOG"; rm -rf "$LOCK" "$WORK"; exit 1
    fi
  elif [ -n "$CPID" ] && ! kill -0 "$CPID" 2>/dev/null && [ ! -f "$RC" ]; then
    echo "error: background job died, state unknown, see $LOG"; exit 1
  fi
  WAITED=$((WAITED + 1))
  [ "$WAITED" -le 1200 ] || { echo "error: timed out, job may still run, see $LOG"; exit 1; }
  sleep 1
done
END=$(wc -c <"$LOG")
if [ "$END" -gt "$START" ]; then tail -c +"$((START + 1))" "$LOG"; fi
exit "$(cat "$RC")"

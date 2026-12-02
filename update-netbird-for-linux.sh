#!/bin/sh
# 升級 Linux（systemd）上以二進位安裝的 NetBird client（/usr/local/bin/netbird）。
# 順序：先在前景檢查、下載並驗證；之後的停服務、換檔、啟動、驗證交給脫離終端的子行程，
# 任一步失敗就把舊檔換回去並重啟。需要換檔時才以 sudo 取得 root；不帶版本即升到最新版。
set -eu
BIN=${NB_BIN:-/usr/local/bin/netbird}
LOG=${NB_UPDATE_LOG:-/var/log/netbird-update.log}
RC="$LOG.rc"
for D in /run /var/lock; do [ -d "$D" ] && break; done
LOCK=${NB_UPDATE_LOCK:-$D/netbird-update.lock}
SELF=$(cd "$(dirname "$0")" && pwd)/$(basename "$0")

setrc() { echo "$1" >"$RC.tmp" && mv -f "$RC.tmp" "$RC"; } # 先寫暫存再 mv，父行程才不會讀到空檔

# 停服務會切斷經 VPN 的 ssh；子行程不能被 SIGHUP／SIGPIPE 帶走，否則中途死掉就沒人 rollback
swap_phase() {
  [ "$(id -u)" -eq 0 ] || { echo "換檔階段需要 root"; exit 1; }
  WORK=${NBUP_WORK:?}; HAVE=${NBUP_HAVE:?}; WANT=${NBUP_WANT:?}
  STOPPED=0; KEEP=0
  echo $$ >"$LOCK/pid" # 鎖交棒給這個行程；父行程據此判斷子行程是否還活著
  # dash 被 SIGTERM／SIGINT 殺掉時不會跑 EXIT trap，所以訊號要另外接
  trap '[ -f "$RC" ] || setrc 1; [ "$KEEP" = 1 ] || rm -rf "$WORK"; rm -rf "$LOCK"' EXIT
  trap on_signal HUP INT TERM
  echo "=== $(date '+%F %T') $HAVE -> $WANT ==="

  put() { # 原子換檔：同一檔案系統內 mv 才不會留下半截檔
    if cp -f "$1" "$BIN.new" && chmod 755 "$BIN.new" && mv -f "$BIN.new" "$BIN"; then return 0; fi
    rm -f "$BIN.new"; return 1
  }
  rollback() {
    trap '' HUP INT TERM
    echo "失敗，換回 $HAVE"
    "$BIN" service stop || true
    if ! put "$WORK/old"; then
      # 唯一的舊檔在 $WORK，不能讓 EXIT trap 刪掉
      if cp -f "$WORK/old" "$BIN.old"; then OLD=$BIN.old; else OLD=$WORK/old; KEEP=1; fi
      echo "警告：還原舊檔失敗，舊版保留在 $OLD"
      echo "手動還原：cp -f $OLD $BIN && chmod 755 $BIN && $BIN service start"
    fi
    "$BIN" service start || true
    sleep 5
    BACK=$("$BIN" version 2>/dev/null) || BACK=unknown
    if [ "$BACK" = "$HAVE" ] && systemctl is-active -q netbird; then
      echo "已換回 ${BACK}，服務運作中"
    else
      echo "警告：換回後異常（版本 ${BACK}，服務 $(systemctl is-active netbird 2>&1 || true)），請手動檢查"
    fi
    setrc 1; exit 1
  }
  on_signal() {
    trap '' HUP INT TERM
    echo "收到終止訊號"
    if [ "$STOPPED" = 1 ]; then rollback; fi
    setrc 1; exit 1
  }

  set +e
  STOPPED=1
  "$BIN" service stop && put "$WORK/netbird" && "$BIN" service start || rollback
  sleep 5
  NOW=$("$BIN" version 2>/dev/null) || NOW=unknown
  if [ "$NOW" != "$WANT" ] || ! systemctl is-active -q netbird; then rollback; fi
  trap '' HUP INT TERM
  if [ "$HAVE" != unknown ]; then echo "完成：${NOW}（舊版留在 $BIN.prev）"; else echo "完成：${NOW}"; fi
  "$BIN" status 2>&1 | grep -E 'Management|Signal' || true
  setrc 0; exit 0
}

if [ "${NBUP_PHASE:-}" = swap ]; then swap_phase; fi

case $(uname -m) in
  x86_64)        ARCH=amd64 ;;
  aarch64|arm64) ARCH=arm64 ;;
  i386|i686)     ARCH=386 ;;
  armv6l|armv7l) ARCH=armv6 ;; # 官方只發 armv6 版，armv7 可直接執行
  *) echo "不支援的架構：$(uname -m)"; exit 1 ;;
esac

[ -x "$BIN" ] || { echo "找不到 ${BIN}，這支腳本只處理二進位安裝"; exit 1; }
# 套件管理工具裝的 netbird 若被這支腳本換掉，下次 apt/dnf 更新會互相打架
OTHER=$(command -v netbird 2>/dev/null || true)
if [ -e /usr/bin/netbird ] || { [ -n "$OTHER" ] && [ "$OTHER" != "$BIN" ]; }; then
  echo "看起來是套件管理工具安裝（${OTHER:-/usr/bin/netbird}），請用它更新"
  exit 1
fi
command -v sha256sum >/dev/null 2>&1 || { echo "找不到 sha256sum，無法驗證下載檔"; exit 1; }

WANT=${1:-}
WANT=${WANT#v}
if [ -z "$WANT" ]; then
  WANT=$(curl -fsSL https://api.github.com/repos/netbirdio/netbird/releases/latest 2>/dev/null \
    | grep -Eo '"tag_name": *"v[0-9]+\.[0-9]+\.[0-9]+"' | grep -Eo '[0-9]+\.[0-9]+\.[0-9]+' || true)
fi
[ -n "$WANT" ] || { echo "取不到最新版號"; exit 1; }
HAVE=$("$BIN" version 2>/dev/null) || HAVE=unknown
if [ "$WANT" = "$HAVE" ]; then echo "已是 $HAVE"; exit 0; fi
[ -n "${NBUP_ELEVATED:-}" ] || echo "$HAVE -> $WANT"

# 要換檔才需要 root；已是最新版就不必輸入密碼
if [ "$(id -u)" -ne 0 ]; then
  command -v sudo >/dev/null 2>&1 || { echo "需要 root 權限，但找不到 sudo"; exit 1; }
  exec sudo env NBUP_ELEVATED=1 NB_BIN="$BIN" NB_UPDATE_LOG="$LOG" NB_UPDATE_LOCK="$LOCK" sh "$SELF" "$WANT"
fi

# 鎖的持有者行程已不在就視為殘留；pid 檔還沒寫出來時一律當作有人持有
if ! mkdir "$LOCK" 2>/dev/null; then
  HOLDER=$(cat "$LOCK/pid" 2>/dev/null || true)
  if [ -n "$HOLDER" ] && ! kill -0 "$HOLDER" 2>/dev/null; then
    rm -rf "$LOCK"
    mkdir "$LOCK" 2>/dev/null || { echo "已有另一個更新在進行（鎖：$LOCK）"; exit 1; }
  else
    echo "已有另一個更新在進行（鎖：$LOCK，PID ${HOLDER:-未知}），請查看 $LOG"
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
curl -fsSL -o "$WORK/nb.tgz" "$BASE/$FILE" || { echo "下載失敗：$BASE/$FILE"; exit 1; }
curl -fsSL -o "$WORK/sums.txt" "$BASE/netbird_${WANT}_checksums.txt" || { echo "下載 checksums 失敗"; exit 1; }
EXPECT=$(awk -v f="$FILE" '$2 == f { print $1 }' "$WORK/sums.txt")
[ -n "$EXPECT" ] || { echo "checksums 裡沒有 $FILE"; exit 1; }
ACTUAL=$(sha256sum "$WORK/nb.tgz" | awk '{ print $1 }')
[ "$EXPECT" = "$ACTUAL" ] || { echo "sha256 不符：預期 ${EXPECT}，實際 $ACTUAL"; exit 1; }
echo "sha256 OK"
tar xzf "$WORK/nb.tgz" -C "$WORK" netbird
[ -s "$WORK/netbird" ] || { echo "壓縮檔裡沒有 netbird"; exit 1; }

# rollback 用的舊檔；.prev 只在舊版本身正常時才更新，免得把壞版存成 prev
cp -f "$BIN" "$WORK/old"
if [ "$HAVE" != unknown ]; then cp -f "$BIN" "$BIN.prev.new" && mv -f "$BIN.prev.new" "$BIN.prev"; fi

rm -f "$RC"
: >>"$LOG"
START=$(wc -c <"$LOG")
HANDED=1
echo "換檔階段改在背景執行（ssh 斷線也不會中斷），記錄：$LOG"
export NBUP_PHASE=swap NBUP_WORK="$WORK" NBUP_HAVE="$HAVE" NBUP_WANT="$WANT" NB_BIN="$BIN" NB_UPDATE_LOG="$LOG"
UNIT=netbird-update-$(date +%Y%m%d%H%M%S)
# 在 netbird 自己的 SSH server 裡執行時，ssh 行程屬於 netbird.service 的 cgroup，停服務會連背景行程一起殺；
# systemd-run 把它放進獨立的 unit。起不來才退回 setsid／nohup
if command -v systemd-run >/dev/null 2>&1 \
   && systemd-run --collect --unit="$UNIT" \
     env NBUP_PHASE=swap NBUP_WORK="$WORK" NBUP_HAVE="$HAVE" NBUP_WANT="$WANT" NB_BIN="$BIN" \
         NB_UPDATE_LOG="$LOG" NB_UPDATE_LOCK="$LOCK" \
     sh -c 'exec sh "$0" </dev/null >>"$1" 2>&1' "$SELF" "$LOG" >/dev/null 2>&1; then
  echo "以 systemd-run 啟動：$UNIT"
else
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
      echo "背景作業沒有啟動，請查看 $LOG"; rm -rf "$LOCK" "$WORK"; exit 1
    fi
  elif [ -n "$CPID" ] && ! kill -0 "$CPID" 2>/dev/null && [ ! -f "$RC" ]; then
    echo "背景作業已中止且沒有留下結果，服務狀態未知，請手動檢查並查看 $LOG"; exit 1
  fi
  WAITED=$((WAITED + 1))
  [ "$WAITED" -le 1200 ] || { echo "等待逾時，背景作業可能仍在執行，請查看 $LOG"; exit 1; }
  sleep 1
done
END=$(wc -c <"$LOG")
if [ "$END" -gt "$START" ]; then tail -c +"$((START + 1))" "$LOG"; fi
exit "$(cat "$RC")"

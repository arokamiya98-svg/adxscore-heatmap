#!/bin/bash
# ============================================================
# hourly_sync.sh — 毎時1回の単発同期ジョブ（常駐しない）
# ============================================================
# 半自動化建て直し v1（ブン指示書 §4(A)）。
# 旧 auto_sync_daily.sh の「常時24h × 60秒 git-pull ループ」を廃止し、
# VPS受信(②)＋週次再生成(④)を「毎時1回走って必ず終わる」ジョブに隔離する。
# スケジューリングは launchd（com.aro.adxscore.hourly / Minute=10）に委ねる。
#
# 役割:
#   - VPSの毎時pushを git pull で受信（run_to で timeout 囲い）
#   - daily/*.csv が日次生成HTMLより新しければ run_daily_calendar.sh を回す
#   - 週次CSV(MT5 Files→mt5_data同期込み)が週次生成物より新しければ run_pipeline.sh を回す
#   - 変更があった分だけ publish push（push前 git pull・run_to 付き）
#   - 終了する（while/sleep の常駐ループ禁止）
#
# 使い方:
#   ./hourly_sync.sh            # 単発実行（launchd が毎時起動）
#
# 禁止:
#   while/sleep 常駐ループ・nohup デーモン化。1回走って必ず終わる。
# ============================================================

set -e
cd "$(dirname "$0")"

MT5_FILES="/Users/aro/Library/Application Support/net.metaquotes.wine.metatrader5/drive_c/Program Files/MetaTrader 5/MQL5/Files"
DEST="mt5_data"

# 週次再生成トリガ（2026-06-26 ②VPS書き移行で監視元を分離）
#   ① 手描きwavelog: Mac MT5 Files を監視（あろさん手描き→Mac MT5実行→run_pipeline が sync で取込）
#   ② 自動集計     : mt5_data/（git pull先）を監視（VPSが毎時EAで書き push → Step1 pull で受信）
#                    ＝Macは②を作らない（受信のみ）。Mac MT5 の②出力は見ない。
WAVELOG_TARGETS=(
  "FractalWaveLog_D1_v3_1.csv"
  "FractalWaveLog_D1_weekly.csv"
  "FractalWaveLog_H4_XAU.csv"
  "FractalWaveLog_H4_weekly.csv"
  "FractalWaveLog_H4_XAU_Vlines.csv"
)
AGG_TARGETS=(
  "H4PhaseAuto_weekly.csv"
  "ADX_Weekly_Above_v4.csv"
)

# 日次カレンダー publish 対象（--no-publish で publish を当方に集約）
# 正本 = data/vps/publish_list.txt（案D 2026-07-21: run_daily_calendar Step2.6 と共有。
# 旧・手動二重管理の同根穴を閉鎖＝7/14 d1_env.json 置き去り事故の恒久対応）
PUBLISH_LIST="data/vps/publish_list.txt"
PUBLISH_FILES_DAILY=()
if [ -f "$PUBLISH_LIST" ]; then
  while IFS= read -r _line; do
    _line="${_line%%#*}"
    _line="$(echo "$_line" | xargs 2>/dev/null || true)"
    [ -n "$_line" ] && PUBLISH_FILES_DAILY+=("$_line")
  done < "$PUBLISH_LIST"
fi
# リスト欠損/空のフォールバック（publishを止めない）
if [ ${#PUBLISH_FILES_DAILY[@]} -eq 0 ]; then
  PUBLISH_FILES_DAILY=(
    "docs/trades_calendar.html"
    "docs/signals_calendar.html"
    "docs/daily_calendar_v3.html"
    # docs/d1_env.json は 2026-12-04 VPS移管（Macは受信のみ・publishしない）
  )
fi

GIT_FETCH_TIMEOUT=15
GIT_PULL_TIMEOUT=45
GIT_PUSH_TIMEOUT=30

LOCKDIR="/tmp/adxscore_hourly_sync.lock"

ts() { date +"%m-%d %H:%M:%S"; }

# fetch連続失敗カウンタ（案A: 3回連続でMac通知。/tmpは再起動リセット=許容）
FAIL_COUNT_FILE="/tmp/adxscore_hourly_fetch_fails"

# ── ポータブル timeout（auto_sync_daily.sh から流用・同一実装）──
# run_to <秒> <コマンド...> : 最大<秒>で実行、超過で TERM→2s後 KILL。戻り値=コマンドrc。
# git は内蔵 timeout が無く、ロック競合/CPU飢餓で無限待ち → Bashハングの温床。ここで強制的に断つ。
run_to() {
  local secs="$1"; shift
  "$@" >/dev/null 2>&1 &
  local cmd_pid=$!
  ( sleep "$secs"; kill -TERM "$cmd_pid" 2>/dev/null; sleep 2; kill -KILL "$cmd_pid" 2>/dev/null ) >/dev/null 2>&1 &
  local killer_pid=$!
  local rc=0
  wait "$cmd_pid" 2>/dev/null || rc=$?
  kill -TERM "$killer_pid" 2>/dev/null || true
  wait "$killer_pid" 2>/dev/null || true
  return $rc
}

# ── 多重起動ガード（atomic mkdir lock）──
# mkdir はアトミック。既に走っていれば即 exit。終了時に必ず lock を外す。
if ! mkdir "$LOCKDIR" 2>/dev/null; then
  echo "[$(ts)] 別の hourly_sync が稼働中（lock: $LOCKDIR）→ 即exit"
  exit 0
fi
trap 'rmdir "$LOCKDIR" 2>/dev/null || true' EXIT INT TERM

echo "[$(ts)] ── hourly_sync 開始 ──────────────────────────"

# ── Step 0: 自己修復ガード（監査 2026-07-21 案A / FM-1対応）────
# Finder系の日付保存コピーで .git 内に「名前 2」複製が混入すると
# git fetch が fatal: bad object で即死する（7/15・7/21 の2回実績）。
# 発生源（手作業由来）は止められないため、毎時ここで無害化する。
STRAYS=$(find .git -type f -name "* 2*" 2>/dev/null || true)
if [ -n "$STRAYS" ]; then
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    rm -f "$s" 2>/dev/null || true
    echo "[$(ts)] 🧹 自己修復: .git内の複製を除去 → $s"
  done <<< "$STRAYS"
fi
# KILLで中断されたgitのロック残骸も掃除（1時間以上残留＝生きてるgitではない）
find .git -maxdepth 1 -name "*.lock" -mmin +60 -delete 2>/dev/null || true
find .git/refs -name "*.lock" -mmin +60 -delete 2>/dev/null || true

# ── Step 1: VPS受信（git fetch → pull）run_to で囲う ───────────
# 失敗/timeout はログして続行（次の毎時で自己回復）。
echo "[$(ts)] git fetch origin main（timeout ${GIT_FETCH_TIMEOUT}s）"
if run_to "$GIT_FETCH_TIMEOUT" git fetch origin main --quiet; then
  echo 0 > "$FAIL_COUNT_FILE" 2>/dev/null || true
  LOCAL_HEAD=$(git rev-parse HEAD 2>/dev/null || echo local)
  REMOTE_HEAD=$(git rev-parse origin/main 2>/dev/null || echo remote)
  if [ "$LOCAL_HEAD" != "$REMOTE_HEAD" ]; then
    echo "[$(ts)] origin/main 更新検知 → git pull --rebase --autostash（timeout ${GIT_PULL_TIMEOUT}s）"
    if run_to "$GIT_PULL_TIMEOUT" git pull --rebase --autostash origin main; then
      echo "[$(ts)] ✅ git pull 完了"
    else
      echo "[$(ts)] ⚠️ git pull 失敗/timeout（続行・次の毎時で自己回復）"
    fi
  else
    echo "[$(ts)] origin/main 変更なし（pull不要）"
  fi
else
  # 連続失敗カウント → 3回で通知（無音停止の防止＝FM-7対応。以降は24回ごと=1日1回）
  N=$(cat "$FAIL_COUNT_FILE" 2>/dev/null | tr -dc '0-9'); N=${N:-0}; N=$((N+1))
  echo "$N" > "$FAIL_COUNT_FILE" 2>/dev/null || true
  echo "[$(ts)] ⚠️ git fetch 失敗/timeout（${N}回連続・続行）"
  if [ "$N" -eq 3 ] || [ $((N % 24)) -eq 0 ]; then
    osascript -e "display notification \"git fetch が${N}回連続失敗。診断: find .git -name '* 2*'\" with title \"ADXSCORE hourly_sync\" sound name \"Basso\"" 2>/dev/null || true
  fi
fi

DID_DAILY=false
DID_WEEKLY=false

# ── Step 2: 日次（②）鮮度照合 → run_daily_calendar.sh ─────────
# daily/*.csv が生成HTML(daily_calendar_v3.html)より新しければ再生成。
GEN_HTML="data/trades/processed/daily_calendar_v3.html"
CSV_LATEST=$(ls -t mt5_data/daily/*.csv 2>/dev/null | head -1)
if [ -n "$CSV_LATEST" ]; then
  CSV_MTIME=$(stat -f %m "$CSV_LATEST" 2>/dev/null || echo 0)
  if [ -f "$GEN_HTML" ]; then
    HTML_MTIME=$(stat -f %m "$GEN_HTML" 2>/dev/null || echo 0)
  else
    HTML_MTIME=0
  fi
  if [ "$CSV_MTIME" -gt "$HTML_MTIME" ]; then
    echo "[$(ts)] ▶ 日次: daily/CSV > 生成HTML → run_daily_calendar.sh --no-open --no-publish（timeout 600s）"
    rc=0
    # 案C: 呼び出しにも上限。kill はラッパーに当たる（孤児gitのロック残骸は Step0 が翌時掃除）
    run_to 600 bash -c './run_daily_calendar.sh --no-open --no-publish > /tmp/_hourly_rdc.txt 2>&1' || rc=$?
    grep -E "(OK 出力|トレード日数|期間|日次CSV|完了|Error|Traceback|❌|失敗|未受信)" /tmp/_hourly_rdc.txt | head -10 || true
    if [ "$rc" -eq 0 ]; then
      echo "[$(ts)] ✅ 日次カレンダー再生成完了"
      DID_DAILY=true
    else
      echo "[$(ts)] ⚠️ run_daily_calendar 失敗 rc=$rc（次の毎時で再試行）"
      echo "[$(ts)]    末尾: $(tail -3 /tmp/_hourly_rdc.txt 2>/dev/null | tr '\n' ' ')"
    fi
  else
    echo "[$(ts)] 日次: daily/CSV は生成HTMLより新しくない（再生成不要）"
  fi
else
  echo "[$(ts)] 日次: mt5_data/daily/*.csv 未受信（スキップ）"
fi

# ── Step 3: 週次（①手描き＋②自動集計）鮮度照合 → run_pipeline.sh ──
# ① wavelog : Mac MT5 Files が weekly_waves.json より新しい（あろさん手描き→Mac MT5実行）
# ② 自動集計: mt5_data/（VPS push→git pull受信）が weekly_waves.json より新しい
#   run_pipeline.sh が ①は sync_mt5_data.sh で取込み、②は git pull 済みの mt5_data/ を読む。
#   ※②は VPS から git pull で届く＝ここで MT5 Files を見ると Mac EA を外したとき検知漏れになる。
WEEKLY_GEN="data/weekly_waves.json"
if [ -f "$WEEKLY_GEN" ]; then
  WEEKLY_GEN_MTIME=$(stat -f %m "$WEEKLY_GEN" 2>/dev/null || echo 0)
else
  WEEKLY_GEN_MTIME=0
fi
WEEKLY_NEWER=false
WEEKLY_REASON=""
# ① 手描きwavelog（Mac MT5 Files 監視）
for f in "${WAVELOG_TARGETS[@]}"; do
  SRC="$MT5_FILES/$f"
  if [ -f "$SRC" ]; then
    M=$(stat -f %m "$SRC" 2>/dev/null || echo 0)
    if [ "$M" -gt "$WEEKLY_GEN_MTIME" ]; then
      WEEKLY_NEWER=true; WEEKLY_REASON="①wavelog:$f"; break
    fi
  fi
done
# ② 自動集計（mt5_data/ = VPS push→git pull受信 を監視）
if [ "$WEEKLY_NEWER" = false ]; then
  for f in "${AGG_TARGETS[@]}"; do
    SRC="$DEST/$f"
    if [ -f "$SRC" ]; then
      M=$(stat -f %m "$SRC" 2>/dev/null || echo 0)
      if [ "$M" -gt "$WEEKLY_GEN_MTIME" ]; then
        WEEKLY_NEWER=true; WEEKLY_REASON="②agg(VPS受信):$f"; break
      fi
    fi
  done
fi
if [ "$WEEKLY_NEWER" = true ]; then
  echo "[$(ts)] ▶ 週次: $WEEKLY_REASON > weekly_waves.json → run_pipeline.sh --no-open --no-push（timeout 600s）"
  rc=0
  # 案B′: --no-push で weekly の commit/push を当方 Step4 に集約（毎時1コミット1push）
  # 案C: 呼び出しにも上限（kill はラッパーに当たる・ロック残骸は Step0 が翌時掃除）
  run_to 600 bash -c './run_pipeline.sh --no-open --no-push > /tmp/_hourly_pipe.txt 2>&1' || rc=$?
  grep -E "(Step|完了|iCloud|GitHub|push|更新|⚠️|Error|Traceback)" /tmp/_hourly_pipe.txt | head -15 || true
  if [ "$rc" -eq 0 ]; then
    echo "[$(ts)] ✅ 週次パイプライン完了"
    DID_WEEKLY=true
  else
    echo "[$(ts)] ⚠️ run_pipeline.sh 失敗 rc=$rc（次の毎時で再試行）"
    echo "[$(ts)]    末尾: $(tail -3 /tmp/_hourly_pipe.txt 2>/dev/null | tr '\n' ' ')"
  fi
else
  echo "[$(ts)] 週次: 週次CSV は weekly_waves.json より新しくない（再生成不要）"
fi

# ── Step 4: publish push（変更分だけ・run_to 付き・push前 pull）─
# 案B′(2026-07-21): 日次=--no-publish・週次=--no-push で commit/push をここに全集約
# ＝毎時1コミット1push（旧: 毎時2〜3push が衝突窓とコミット洪水の源だった）。
PUBLISH_FILES=("${PUBLISH_FILES_DAILY[@]}")
# 週次成果物も拾う（run_pipeline.sh が push 済なら git status は clean → no-op）
PUBLISH_FILES+=("docs/heatmap_v14.html" "data/weekly_waves.json")

if [ "$DID_DAILY" = true ] || [ "$DID_WEEKLY" = true ]; then
  # 実在し、かつ差分があるファイルだけを add 対象にする
  TO_ADD=()
  for f in "${PUBLISH_FILES[@]}"; do
    [ -f "$f" ] || continue
    if [ -n "$(git status --porcelain -- "$f" 2>/dev/null)" ]; then
      TO_ADD+=("$f")
    fi
  done
  if [ ${#TO_ADD[@]} -gt 0 ]; then
    echo "[$(ts)] ▶ publish: ${TO_ADD[*]}"
    echo "[$(ts)]   push前 git pull --rebase --autostash（timeout ${GIT_PULL_TIMEOUT}s）"
    run_to "$GIT_PULL_TIMEOUT" git pull --rebase --autostash origin main \
      || echo "[$(ts)] ⚠️ push前 pull 失敗/timeout（続行・push が衝突したら次の毎時で回復）"
    if git add "${TO_ADD[@]}" 2>/dev/null \
       && git commit -q -m "chore: hourly_sync auto-publish" -- "${TO_ADD[@]}"; then
      if run_to "$GIT_PUSH_TIMEOUT" git push origin main; then
        echo "[$(ts)] ✅ push 完了"
      else
        echo "[$(ts)] ⚠️ git push 失敗/timeout（次の毎時で再試行）"
      fi
    else
      echo "[$(ts)] publish: commit対象なし（既にpush済 or 差分消失）"
    fi
  else
    echo "[$(ts)] publish: 公開ファイルに差分なし（再生成したが内容同一 or 内蔵pushで済）"
  fi
else
  echo "[$(ts)] publish: 日次・週次とも再生成なし → push不要"
fi

echo "[$(ts)] ── hourly_sync 終了 ──────────────────────────"
exit 0

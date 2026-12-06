#!/usr/bin/env python3
"""
generate_d1_env_json.py
───────────────────────
D1環境札 Widget 用 JSON 生成（SPEC: data/scriptable/SPEC_d1_env_widget_v1.md §3）

入力: mt5_data/daily/daily_aggregate.csv（UTF-8-sig・VPS正本・読み取りのみ）
      mt5_data/daily/dxy_env.csv（UTF-8-sig・VPS正本・読み取りのみ・欠落許容）
出力: docs/d1_env.json

生成ロジック（SPEC §3 の表に準拠）:
  adx_state       : d1_adx22 < 20 → "RANGE"（方向を出さない）/ >= 20 → d1_di_dir
  di_spread       : 最新 d1_di_spread（符号付き・負=DI-優勢）
  spread_range_5d : 直近5営業日の d1_di_spread の min/max
  spread_label    : |spread| 段階  <5 拮抗 / 5〜10 揺らぎ / 10〜16 優勢 / ≥16 一方通行
  atr_ratio       : 最新 d1_atr22_42_ratio
  atr_cross_dir   : ratio >= 1.0 → "UP"（拡張）/ < 1.0 → "DOWN"（収束）
  atr_cross_days  : 1.0跨ぎの直近位置からの営業日数。範囲内に跨ぎ無し → 99

DXY環境札ブロック（SPEC: data/scriptable/SPEC_dxy_env_card_v1.md §4・2026-07-15 追加）:
  dxy.date            : dxy_env.csv 採用行（営業日フィルタ後の最新行）の日付
  dxy.adx56           : 最新 dxy_adx56（小数1桁）
  dxy.di_spread       : 最新 dxy_di_spread（符号付き小数1桁・+ = USD_UP）
  dxy.di_dir          : dxy_di_dir をそのまま（"USD_UP"/"USD_DN"・EAが正本）
  dxy.depth_label     : |spread| 丸め後の段階  <2 拮抗 / 2〜5 揺らぎ / 5〜10 優勢 / ≥10 一方通行
                        ★D1の spread_label（5/10/16）とは別の物差し（混同禁止）
  dxy.spread_range_5d : 土日除外後系列の直近5行の di_spread min/max（小数1桁）
  ※ dxy_env.csv 欠落 / 全行パース不能 → "dxy" キー自体を出さない
    （widget側は「取得待ち」表示）。既存D1部の出力は一切変えない。

実装メモ（2026-07-10 ブン）:
  ⚠️ 土曜行の除外 — daily_aggregate.csv には土曜行が混ざる（VPS EA は
     土曜JST朝も稼働し、D1値は金曜バーの複製になる。例: 2026-07-04 行は
     2026-07-03 と同一のD1値）。EA の d1_cross_bars は D1バー数＝営業日
     ベースなので、CSV行数を素で数えると土曜行の分だけズレる。
     → D1系列は weekday>=5（土日）の行を除外してから数える。
     spread_range_5d も同じ除外後系列の直近5行（=真の直近5営業日）を使う。
  ・カウント規約 — クロス後最初の同サイド行を「0日目」とする
     （= 同サイド営業日行数 - 1）。突合実績: signal_fires.csv #416
     （2026-07-08 発火, d1_cross_bars=21, cross_dir=BU）と一致。
  ・動脈原則 — データ増加が常態のため固定件数 assert は置かない。
  ・ラベル分類は表示値（丸め後）で行い、数値とラベルの見た目矛盾を防ぐ。

VPS移管メモ（2026-12-04 ブン）:
  生成主体を Mac(run_daily_calendar Step2.55) → VPS(vps_data_pool_push.sh) へ移管。
  Windows + Git Bash でも同一出力になるよう以下を固定:
  ・書込は一時ファイル→os.replace の原子的置換（途中死で壊れたJSONを残さない）
  ・改行は LF 固定（newline="\n"・CRLF化で全行diffを出さない）
  ・stdout/stderr は UTF-8 に再設定（cp932/cp1252 コンソールで絵文字printが
    UnicodeEncodeError → 非0終了、を防ぐ）
  ・generated_at 以外が前回と同一なら書き込まない（VPSの "no change → skip"
    を generated_at だけの差分で潰さない＝無駄commit防止）。widget は
    generated_at を参照しない（鮮度は updated / dxy.date で判定）。
  ・--out PATH でテスト用の出力先差し替え可（既定 docs/d1_env.json）。
  ・書き手ガード: 既定出力（docs/d1_env.json）へは環境変数 D1ENV_WRITER=vps
    （vps_data_pool_push.sh が付与）か --force の時だけ書く。Macで素で叩くと
    書かずに rc=3 で止まる（Macが書く→VPSと二重書き→rebase衝突で②③の動脈ごと
    停止、を構造的に防ぐ）。Macで中身を見たい時は --out で別パスへ。
"""

import argparse
import csv
import json
import os
import sys
from datetime import datetime
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DAILY_AGG = ROOT / "mt5_data" / "daily" / "daily_aggregate.csv"
DXY_CSV = ROOT / "mt5_data" / "daily" / "dxy_env.csv"
OUT_JSON = ROOT / "docs" / "d1_env.json"

CROSS_DAYS_CAP = 99  # 跨ぎ無し/超長期は 99 固定（widget側で "99+" 表示）


def load_business_rows(path):
    """daily_aggregate.csv を読み、土日行を除外した営業日行リストを返す。

    各要素: {"date": date, "spread": float, "ratio": float, "row": dict}
    パース不能行は黙ってスキップ（動脈は増加が常態・防御的に）。
    """
    rows = []
    with open(path, encoding="utf-8-sig") as f:
        for r in csv.DictReader(f):
            try:
                d = datetime.strptime(r["date"], "%Y-%m-%d").date()
                spread = float(r["d1_di_spread"])
                ratio = float(r["d1_atr22_42_ratio"])
            except (KeyError, ValueError, TypeError):
                continue
            if d.weekday() >= 5:  # 土日行=金曜D1バーの複製 → 除外
                continue
            rows.append({"date": d, "spread": spread, "ratio": ratio, "row": r})
    return rows


def spread_label(abs_spread):
    """|spread| の段階ラベル（SPEC §3・2026-03〜07実測102日の四分位ベース）"""
    if abs_spread < 5:
        return "拮抗"
    if abs_spread < 10:
        return "揺らぎ"
    if abs_spread < 16:
        return "優勢"
    return "一方通行"


def dxy_depth_label(abs_spread):
    """DXY |spread| の深さラベル（SPEC_dxy_env_card_v1 §2・HFM USDIndex実測）。

    ★D1環境札の spread_label（5/10/16）とは別スケール。混同しない。
    判定は表示値（小数1桁丸め後）で行う（数値とラベルの見た目矛盾防止）。
    """
    if abs_spread < 2:
        return "拮抗"
    if abs_spread < 5:
        return "揺らぎ"
    if abs_spread < 10:
        return "優勢"
    return "一方通行"


def build_dxy_block(path):
    """dxy_env.csv → d1_env.json の "dxy" ブロック dict を返す。

    ファイル欠落 / 全行パース不能 / 読込例外 → None（キー省略＝グレースフル）。
    営業日フィルタ（weekday>=5 除外・土曜行地雷はD1と同根）と
    「表示値で分類」規約は D1 部と同じものを踏襲する。
    """
    if not path.exists():
        return None

    rows = []
    try:
        with open(path, encoding="utf-8-sig") as f:
            for r in csv.DictReader(f):
                try:
                    d = datetime.strptime(r["date"], "%Y-%m-%d").date()
                    spread = float(r["dxy_di_spread"])
                    adx56 = float(r["dxy_adx56"])
                except (KeyError, ValueError, TypeError):
                    continue
                if d.weekday() >= 5:  # 土日行=金曜バー由来の複製 → 除外
                    continue
                rows.append({"date": d, "spread": spread, "adx56": adx56, "row": r})
    except OSError:
        return None
    if not rows:
        return None

    latest = rows[-1]
    di_spread = round(latest["spread"], 1)

    # 直近5営業日（除外後系列の末尾5行）の spread レンジ
    last5 = [r["spread"] for r in rows[-5:]]

    return {
        "date": latest["date"].isoformat(),
        "adx56": round(latest["adx56"], 1),
        "di_spread": di_spread,
        "di_dir": latest["row"].get("dxy_di_dir", "").strip(),
        "depth_label": dxy_depth_label(abs(di_spread)),
        "spread_range_5d": {"min": round(min(last5), 1), "max": round(max(last5), 1)},
    }


def atr_cross_days(ratios):
    """ratio系列（古→新）を最新から遡り、1.0跨ぎからの営業日数を返す。

    クロス後最初の同サイド行を0日目とする（EA d1_cross_bars と同規約）。
    データ範囲内に跨ぎが無ければ 99。
    """
    latest_up = ratios[-1] >= 1.0
    same_side = 0
    for r in reversed(ratios):
        if (r >= 1.0) == latest_up:
            same_side += 1
        else:
            return min(same_side - 1, CROSS_DAYS_CAP)
    return CROSS_DAYS_CAP


def same_payload(path, out):
    """既存JSONと generated_at 以外が同一なら True（読めない/無い → False）。"""
    try:
        with open(path, encoding="utf-8") as f:
            prev = json.load(f)
    except (OSError, ValueError):
        return False
    a = {k: v for k, v in prev.items() if k != "generated_at"}
    b = {k: v for k, v in out.items() if k != "generated_at"}
    return a == b


def write_atomic(path, out):
    """一時ファイルへ書いてから os.replace（LF固定・UTF-8）。"""
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".tmp")
    with open(tmp, "w", encoding="utf-8", newline="\n") as f:
        json.dump(out, f, ensure_ascii=False, indent=2)
        f.write("\n")
    os.replace(tmp, path)


def main():
    for stream in (sys.stdout, sys.stderr):
        try:
            stream.reconfigure(encoding="utf-8", errors="replace")
        except (AttributeError, ValueError):
            pass

    ap = argparse.ArgumentParser(description="D1環境札 d1_env.json 生成")
    ap.add_argument("--out", type=Path, default=OUT_JSON,
                    help="出力先（既定 docs/d1_env.json・テスト時に差し替え）")
    ap.add_argument("--force", action="store_true",
                    help="書き手ガードを無視して既定出力へ書く（緊急時のみ・VPS停止時の手動代行等）")
    args = ap.parse_args()
    out_path = args.out

    if (out_path.resolve() == OUT_JSON.resolve()
            and os.environ.get("D1ENV_WRITER") != "vps" and not args.force):
        print("⛔ docs/d1_env.json の書き手は VPS（vps_data_pool_push.sh）です。", file=sys.stderr)
        print("   Macで確認するなら --out <別パス>、緊急代行なら --force（push前に要相談）。", file=sys.stderr)
        return 3

    if not DAILY_AGG.exists():
        print(f"❌ 入力が見つかりません: {DAILY_AGG}", file=sys.stderr)
        print("   git pull --rebase origin main で VPS プールを受信してください。", file=sys.stderr)
        return 1

    rows = load_business_rows(DAILY_AGG)
    if not rows:
        print(f"❌ 有効行ゼロ: {DAILY_AGG}", file=sys.stderr)
        return 1

    latest = rows[-1]
    lr = latest["row"]

    adx22 = round(float(lr["d1_adx22"]), 1)
    di_plus = round(float(lr["d1_di_plus"]), 1)
    di_minus = round(float(lr["d1_di_minus"]), 1)
    di_spread = round(latest["spread"], 1)
    atr_ratio = round(latest["ratio"], 2)

    # adx_state: ADX閾値未達=RANGE（方向を出さない）/ 達 → DI方向そのまま
    adx_state = "RANGE" if adx22 < 20 else lr["d1_di_dir"].strip()

    # 直近5営業日の spread レンジ（土日除外後系列の末尾5行）
    last5 = [r["spread"] for r in rows[-5:]]
    range_5d = {"min": round(min(last5), 1), "max": round(max(last5), 1)}

    out = {
        "updated": latest["date"].isoformat(),
        "generated_at": datetime.now().strftime("%Y-%m-%d %H:%M"),
        "adx22": adx22,
        "adx_state": adx_state,
        "di_plus": di_plus,
        "di_minus": di_minus,
        "di_spread": di_spread,
        "spread_range_5d": range_5d,
        "spread_label": spread_label(abs(di_spread)),
        "atr_ratio": atr_ratio,
        "atr_cross_dir": "UP" if latest["ratio"] >= 1.0 else "DOWN",
        "atr_cross_days": atr_cross_days([r["ratio"] for r in rows]),
    }

    # DXY環境札ブロック（欠落時はキー省略・既存D1部の出力は不変）
    dxy = build_dxy_block(DXY_CSV)
    if dxy is not None:
        out["dxy"] = dxy

    out_path = out_path.resolve()
    if same_payload(out_path, out):
        print(f"  🏷  d1_env.json: 内容変化なし（generated_at以外同一）→ 書込スキップ {out['updated']}")
        return 0

    write_atomic(out_path, out)

    try:
        shown = out_path.relative_to(ROOT)
    except ValueError:
        shown = out_path
    print(f"  🏷  d1_env.json: {out['updated']} {out['adx_state']} ADX{out['adx22']} "
          f"DI{out['di_spread']:+.1f}({out['spread_label']}) "
          f"ATR {out['atr_cross_dir']} {out['atr_cross_days']}日 → {shown}")
    if dxy is not None:
        print(f"  💵 dxy: {dxy['date']} {dxy['di_dir']} ADX{dxy['adx56']} "
              f"DI{dxy['di_spread']:+.1f}({dxy['depth_label']})")
    else:
        print("  💵 dxy: dxy_env.csv 無し/読取不能 → dxyキー省略（widgetは取得待ち表示）")
    return 0


if __name__ == "__main__":
    sys.exit(main())

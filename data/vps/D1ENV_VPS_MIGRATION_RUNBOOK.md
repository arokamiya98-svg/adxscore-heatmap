# d1_env.json 生成 Mac→VPS 移管 runbook

> 作成: 2026-12-04 ブン / 契機: Mac AutoPowerOff スリープ（12/02 08:52〜12/04 18:27）で d1_env.json が58h停止
> 目標: VPS が毎時 `docs/d1_env.json` を生成→push。Mac は受信のみ（③daily と同じ住み分け＝書き手は常に1人）
> 区分: CSV3分類の外側に「④ VPS生成の公開物」として追加（材料=③daily_aggregate / dxy_env・VPSのみ書く）

---

## 変更点（1コミットでデプロイ）

| ファイル | 変更 |
|---|---|
| `scripts/vps_data_pool_push.sh` | Step 3.5 新設: **pull の後**で generator 実行 → `docs/d1_env.json` を add。失敗/Python無しは WARN のみで②③pushは継続。ログ末尾に `④d1env=ok/fail/skip`。DRY_RUN で Python 検出結果を表示 |
| `scripts/generate_d1_env_json.py` | 出力ロジック不変。原子的書込(tmp→os.replace)・LF固定・stdout UTF-8化・generated_at以外同一なら書かない・`--out`・**書き手ガード**（既定出力へは `D1ENV_WRITER=vps` か `--force` の時だけ書く。Macで素で叩くと rc=3） |
| `run_daily_calendar.sh` | Step 2.55（生成）撤去、publish フォールバックから d1_env.json 除去 |
| `hourly_sync.sh` | publish フォールバックから d1_env.json 除去 |
| `data/vps/publish_list.txt` | `docs/d1_env.json` をコメントアウト（Mac は push しない） |

---

## Step 0: VPS の Python 確認（★デプロイ前に必須・RDP or VPSおぱ）

Python が無いまま入れると「Mac停止・VPS skip」で d1_env.json が止まる。**先に確認**。

Git Bash で:
```bash
cd /c/Users/Administrator/adxscore-heatmap
git diff --name-only --diff-filter=U      # 何か出たらSTOP（UU居残り）
py -3 --version; python --version; python3 --version
py -3 -c "import sys; print(sys.version)"   # 実際に起動できるか（ストア誘導スタブ除外）
```

- どれかで **3.7以上が実際に起動**すればOK → Step 1 へ（generator は標準ライブラリのみ・pandas不要）
- 全滅 / 「Microsoft Store から…」と出る → 入れる:
  - `winget install -e --id Python.Python.3.12 --scope machine`（winget無ければ python.org の Windows installer で **"Add python.exe to PATH" ＋ "Install for all users"**）
  - **新しい** Git Bash を開いて `py -3 --version` 再確認
  - schtasks は Administrator のログオン環境で走る。インストール後に一度 RDP「切断」→再接続してから Step 2 の手動確認をすると確実
- どうしても入れられない → ここで止めてメインおぱへ（代替案: generator を awk 移植 / 系統B EA が JSON を直接書く＝コー案件）

## Step 1: Mac からデプロイ（おぱ）

前提チェック（Mac）:
```bash
git status --short docs/d1_env.json        # 空であること（d1_env を dirty にしたまま切替えない）
```
コミット＆push（上表5ファイルを**1コミット**で）:
```bash
git add scripts/vps_data_pool_push.sh scripts/generate_d1_env_json.py run_daily_calendar.sh hourly_sync.sh data/vps/publish_list.txt data/vps/D1ENV_VPS_MIGRATION_RUNBOOK.md
git commit -m "feat: d1_env.json 生成を VPS へ移管（Macは受信のみ）"
git pull --rebase --autostash origin main && git push origin main
```
- この push で Mac の未push分も全部出る＝「Mac の d1_env 入り未pushコミットが後から刺さる」穴も同時に塞がる
- ※ Mac は作業ツリーの時点で既に生成停止している（launchd は作業ツリーの run_daily_calendar.sh を叩く）

## Step 2: VPS が拾う（全自動・人手不要）

- 次の毎時 :00 … pull でコミット受信（**このrunは旧スクリプト**＝④無し・正常）
- その次の :00 … 新スクリプトで ④ 生成開始
- ＝空白は最大 約2h（widget の鮮度⚠は3日超なので表示影響なし）
- 空白を即埋めたい場合のみ（:00 前後5分は避ける＝schtasks と同時実行しない）:
  ```bash
  cd /c/Users/Administrator/adxscore-heatmap && git pull --rebase --autostash origin main
  DRY_RUN=1 bash scripts/vps_data_pool_push.sh | tail -3   # "python: py -3 → docs/d1_env.json を生成予定"
  ```
  （本走は schtasks に任せる。③が無変化の時間は skip＝④も派生なので無変化で正しい）

## Step 3: 検収

VPS:
```bash
tail -5 /c/Users/Administrator/adxscore-heatmap/vps_pool.log   # "OK push 完了 (③daily=4 ②agg=2 ④d1env=ok)"
```
Mac:
```bash
git log -3 --format='%h %ad %s' --date=iso -- docs/d1_env.json   # "data: VPS pool update" が並ぶ
grep generated_at docs/d1_env.json
```
- `④d1env=skip` → Python未検出（Step 0 へ戻る）／ `fail` → vps_pool.log に generator の Traceback が出ている
- 公開URL `.../adxscore-heatmap/d1_env.json` と iPhone widget は従来通り（JSON形式不変）

## ロールバック（★2段階・順番厳守）

一気に戻すと「VPSも書く・Macも書く」時間帯ができ、docs/d1_env.json で rebase 衝突 → VPS の pull が毎時失敗 → **②③の動脈ごと停止**する。

1. **先に VPS を止める**: `scripts/vps_data_pool_push.sh` の Step 3.5 ブロックだけ削除して push
2. vps_pool.log の `OK push 完了` 行から `④d1env=` が**消えた**のを確認（≒2h後）
3. **その後に Mac を戻す**: run_daily_calendar.sh の Step 2.55 復活（`D1ENV_WRITER=vps` を付けて呼ぶか `--force`）＋ publish_list に `docs/d1_env.json` 復帰

## 緊急代行（VPS停止中に Mac で1回だけ焼く）

```bash
python3 scripts/generate_d1_env_json.py --force && git add docs/d1_env.json && git commit -m "chore: d1_env 手動代行" && git pull --rebase origin main && git push origin main
```
VPS が同じ時間帯に生きていれば衝突しうる＝**VPS が本当に止まっている時だけ**（vps_pool.log / git log で確認してから）。

## 地雷リマインダ

- UU居残り → push永久停止（Step 0 の `--diff-filter=U`）。生成を pull の**後**に置いたのはこれを踏まないため
- Windows の `python3` / `python` は WindowsApps のストア誘導スタブのことがある → push.sh は実起動確認で検出
- 書き手は常に1人: Mac で `generate_d1_env_json.py` を素で叩いても書かない（rc=3）。中身確認は `--out /tmp/x.json`

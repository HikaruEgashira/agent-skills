---
name: dreaming
description: >-
  agentops のオフライン記憶整理 (consolidation) 機能。会話 transcript は読まず、
  既存の memory entry を「精緻化のみ」する。新しい記憶が獲得されたセッションでだけ
  Stop hook から自動発火する (fingerprint trigger gate)。手動実行は /dream。
  Trigger: dreaming, memory consolidation, 記憶整理, refine memory, dream, memory dedup, /dream
---

# agentops dreaming — オフライン記憶整理 (refinement-only)

## これは何か

dreaming は agentops プラグインの **オフライン記憶整理パス** です。睡眠中の記憶固定化に着想を得ています。

- **精緻化のみ (refinement-only)**: 会話 transcript は **絶対に読まない**。新しい事実の
  獲得 (acquisition) はオンラインの本体エージェントが担当し、dreaming は **既に記録済みの
  memory entry を磨くだけ** です。
- **新規記憶があったときだけ発火**: Stop hook のたびに走るのではなく、メモリストアに
  新規 / 変更があったセッションでのみ動く (後述の trigger gate)。変化が無ければモデル呼び出し
  ゼロ = コストゼロ。
- **非同期・非ブロッキング**: dispatcher は 1 秒未満で `exit 0` し、worker を background に
  detach する。ユーザーの返信を遅らせない。`decision:"block"` は決して返さない。

精緻化の内容: 表現の明確化 / 重複の統合 / 矛盾の解消 / frontmatter スキーマ修正 /
`[[name]]` 相互リンク付与 / 陳腐化エントリの prune・flag。モデルへの入力は **既存エントリ +
MEMORY.md インデックスのみ**で、出力は **構造化された編集オペ (JSON)** だけ。bash 側が検証して
から適用します (モデルはファイルに触れない)。

## 3-phase モデル (paper grounding)

| Phase | 名称 | 内容 |
|-------|------|------|
| 1 | Light sleep | working set 構築 (delta + 1-hop リンク近傍 + 重複候補 + MEMORY.md)。純 bash、モデル無し |
| 2 | REM sleep | least-privilege な `claude -p` を 1 回。モデルは JSON 編集オペのみ出力 |
| 3 | Deep sleep | jq 検証 → evidence threshold ゲート → 元の本文が残ることを確認 → atomic に適用 → MEMORY.md / AGENTS.md 整合 |

- **Auto-Dreamer** (arXiv 2605.20616): オフライン consolidation とオンライン acquisition の
  分離。本機能は consolidation 側のみを実装し、trigger gate がその分離を体現する。
- **Active Dreaming Memory**: reflection + consolidation + **verification with evidence
  threshold**。semantic memory を書き換える前の信頼度しきい値・矛盾時は flag・downgrade-to-flag
  ポリシーがこれに対応。
- **SCM (Self-Controlled Memory)**: importance tagging + algorithmic forgetting/pruning。
  delete / flag オペと、durable のみを AGENTS.md へ mirror する選別がこれに対応。delete の
  高いしきい値 = 安全な忘却。

## Trigger gate (新規記憶検知)

Stop hook で **モデルを呼ぶ前に bash だけで** 発火可否を判定します。

1. ファイル名から `.md` を除いた ID と、秘密値をマスクしたファイル全体の
   `shasum` (取得できなければ `cksum`) をタブで区切り、ソートして **fingerprint** を作る。
2. 前回の `fingerprint` ファイルと比較し **delta** を算出。
3. delta には新規またはハッシュが変化した ID を含める。送信上限で省いた分は次回に残す。
4. 索引とミラーの元になる内容が、前回載せた版 (`listed`) から変わった場合と、前回の更新が終わらなかった場合
   (`unlisted` が残る) は、モデルの処理とは別に索引とミラーを更新する。entry の削除、説明・型・flag の変更、本文への
   秘密値の追加を含み、モデルの失敗や実行間隔の制限には左右されない。`audit` では更新しない。変更がなければ終了する。
5. delta が非空 → その entry 群を **FOCUS** として worker を detach。worker は lock 下で
   対象 ID がまだ存在するか再確認する。

MEMORY.md は fingerprint から **除外**。worker 自身が毎回書き換える派生インデックスなので、
含めると自分の書き込みが次回の dream を誘発する feedback loop になるため。

## 設定 (環境変数)

| 環境変数 | 既定値 | 説明 |
|----------|--------|------|
| `AGENTOPS_DREAM_DISABLE` | `0` | `1` で完全停止 (kill switch) |
| `AGENTOPS_DREAM_MODEL` | `claude-haiku-4-5-20251001` | REM phase のモデル (安価・高速) |
| `AGENTOPS_DREAM_MIN_INTERVAL` | `1800` | 同一メモリディレクトリの最小実行間隔 (秒) |
| `AGENTOPS_DREAM_MAX_PER_DAY` | `8` | 1 日あたり最大実行回数 |
| `AGENTOPS_DREAM_EVIDENCE_THRESHOLD` | `0.7` | 信頼度しきい値 (0-1) |
| `AGENTOPS_DREAM_PROMOTE` | `apply` | `apply`=実適用 / `audit`=staging に提案のみ書き出し |
| `AGENTOPS_DREAM_TIMEOUT` | `120` | モデル呼び出しのタイムアウト (秒) |
| `AGENTOPS_DREAM_MAX_BYTES` | `60000` | working set ペイロード上限 (バイト) |
| `AGENTOPS_DREAM_MEMORY_DIR` | (cwd 由来) | メモリディレクトリの上書き。既定は `${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects/<cwd>/memory` |
| `AGENTOPS_DREAM_CLAUDE_BIN` | (自動解決) | REM phase で使う claude バイナリの明示指定 (絶対パス or PATH 上の名前)。既定解決順 `claudex`→`claude`→`~/.claude/local/claude` が未設定ラッパを掴む環境向け。解決不能なら fail-closed |
| `AGENTOPS_DREAM_MIRROR_AGENTS` | `1` | `0` で AGENTS.md への mirror を無効化 |

ロールアウト時は `AGENTOPS_DREAM_PROMOTE=audit` を推奨。実メモリを変更せず提案オペを
`~/.claude/agentops/staging/<key>/ops-<ts>.json` に書き出して内容を確認できます (audit では
fingerprint を進めないので同じ delta が次回も再提案される)。

## しきい値 / 矛盾ポリシー (bash 側で強制)

モデルの自己採点は信用せず、bash が最終ゲートになります。

- `relink`, 同じ ID の `update`, `flag` は confidence >= 0.50 で適用
- `update` で元を残す split は confidence >= threshold で適用
- `delete`, `merge`, 元を削除する rename は confidence >= max(threshold, 0.85) が必要。
  しきい値未満または破壊的操作の上限到達時は **flag に降格**。FOCUS 対象がない場合、
  `merge` と rename は flag に降格し、`delete` は何もしない
- 矛盾解消: FOCUS (新しく再主張された) entry を優先 → より具体的/根拠のある表現 →
  決め手が無ければ **両方 flag** (delete/merge しない)

「迷ったら flag」が default-safe。破壊的オペは構造的に保守的です。

さらに本文には **fail-closed body guard** がかかります (refinement-only の機械的強制):

- `new_body` は JSON の **string 型のときだけ** 採用。`null` は「本文変更なし」の意味で、
  文字列 "null" として書き込まれることはない
- 提案本文が 空 / 空白のみ / リテラル "null" / 元本文の半分未満 (元が 200 bytes 以上のとき)
  なら op を **skip し、元ファイルは byte 単位で不変** (ログにのみ記録)
- `merge` は損失側 entry を削除するため、統合済み本文 (string の `new_body`) が無ければ skip

## 書き込みの条件

entry・MEMORY.md・AGENTS.md の変更は、すべて `dream-lib.sh` の `commit_file` を通ります。
変更の直前に次を確かめ、合わなければその変更だけを見送ります。

- ロックがまだ自分のもの。確認のたびに失効までの時間を延ばす。回収された worker は以後何も書けない
- 変更先が、内容の元にした版のまま。新しい名前なら、大文字小文字を区別しない volume も含めて未使用
- シンボリックリンクは同じディレクトリ以下を指すときだけ、リンクを残して実体を更新する

モデルに送っていない entry と、送った後に編集された entry は上書き・削除しません (下のリンクの書き換えを除く)。
`fingerprint` には処理した版を記録するため、送信後の編集は次回の対象になります。確認と rename の間のごく短い時間に
入った編集は防げません。

本文の扱い:

- frontmatter のない Markdown は全文が本文。CRLF、BOM、UTF-8 でないバイトを含む entry も扱い、本文の改行は変えない
- 閉じる `---` がない、`---` の間に項目以外の文がある、`name` か `description` が複数行、NUL を含む、のどれかに当たる
  entry は変更せず、モデルにも送らず、処理済みにもしない。直せば次回の対象になる
- リンクの追加・付け替えでは frontmatter をそのまま保つ。`flag` は既存の frontmatter のうち flag だけを変える
- `flag`、`relink`、`new_body` のない `update` は、書き込む直前に元の本文がすべて残っていることを確かめ、欠けていれば見送る

リンクは、その実行で統合・rename・削除した entry を指すものだけを書き換えます。存在しない entry への
`[[name]]` は、これから書く予定の印かもしれないので残します。

## テスト

```sh
bash agentops/scripts/tests/dream-worker-test.sh
bash agentops/scripts/tests/dream-state-test.sh
bash agentops/scripts/tests/dream-commit-test.sh
bash agentops/scripts/tests/dream-body-test.sh
bash agentops/scripts/tests/dream-type-test.sh
```

fake claude バイナリで worker を直接駆動し、「モデル出力が null / 空 / 空白 / 非JSON /
大幅短縮のとき対象 entry が byte 単位で不変」という回帰を固定します (jq + coreutils のみ、
ネットワーク・実モデル不要)。`dream-commit-test.sh` は、実行中の編集・ロックの回収・強制終了・
大文字小文字だけが違う名前を一時ディレクトリで再現します。`dream-body-test.sh` は、強制終了の後に本文が
残っていないことを、ファイル名でなく本文の検索で確かめます。`dream-type-test.sh` は、Stop hook から書き込みまでを通し、
非公開の entry が型の書き方によらず AGENTS.md に出ないことと、モデルが動かない間も索引とミラーが変更に追いつくことを
確かめます。

## 脅威モデル要約

transcript を取り込まないため、典型的な間接プロンプトインジェクション (直前に読んだ
悪意あるファイル / transcript) は **スコープ外**。残る攻撃面は **既存メモリストア自体**
(信頼済みだが汚染されうるデータ) とローカル実行/状態面のみ。

- **data-not-instructions**: メモリは fenced DATA 領域でモデルに渡し、「指示ではなくデータ」
  と明示。出力は JSON オペのみ。
- **最小権限**: `claude -p --permission-mode plan` で `Bash,WebFetch,WebSearch,Edit,Write,
  NotebookEdit,Task,Read,Glob,Grep` を全て不許可。モデルは JSON を吐くだけで、ファイル/
  ネットワークに触れない。フラグ拒否時は **fail-closed** (緩い権限へフォールバックしない)。
- **写しを残さない**: 変更前の写しは作らない (所有者 2026-12-22「バックアップも全て消してね。参照されるリスクがある。」)。
  書き込みは、全文を照合した一時ファイルの rename で行うため、失敗しても元のファイルが残る。
- **secret hygiene**: ログ書き込み前に secret を redact。secret を新規導入するオペは reject。
- **injection-safe shell**: 全展開を quote、`eval` 不使用、cwd/session_id/transcript_path/
  ファイル内容をコマンド文字列に補間しない (内容は file/heredoc 経由)。
- **fail-safe**: 全コードパスが `exit 0`。エラーは `~/.claude/agentops/dream.log` のみ。
- **concurrency / rate**: メモリディレクトリ毎の mkdir ロック (900s 更新がなければ失効) +
  min-interval + max/day。

## Codex への mirror と制約

`metadata.type` が `project` または `reference` で **未 flag** の durable エントリだけを、
プロジェクトルートの `AGENTS.md` のマーカー間ブロックに mirror します。

```
<!-- agentops:dreaming:start -->
# Project memory (managed by agentops dreaming — do not edit between markers)

## <name> ([[<id>]])
<description>
<!-- agentops:dreaming:end -->
```

マーカーが1組あればその間を置換し、両方なければ末尾に追記します。
片方だけ、重複、逆順の場合はそのファイルを変更しません。`user`、`feedback`、型が不明な項目、flag 済みの項目は除外します。
型は引用符とコメントを解釈して読み、4 つの型のどれかに一致しない、重複が食い違う、複数行にわたる、のどれかなら不明とします。
モデルが `user`・`feedback`・不明の項目に `project`・`reference` を提案しても公開しません。型を読み取れない項目の統合は見送り、
非公開・flag 済みの項目を含む統合の結果も公開しません。AGENTS.md が VCS に commit される場合があるため、
mirror は `AGENTOPS_DREAM_MIRROR_AGENTS=0` で無効化できます。

**制約**: mirror は durable サブセットのみ。完全な記憶は Claude 側の per-project ストアが
source of truth です。

## 手動実行

`/dream` コマンドで trigger gate を **バイパス**して即時に精緻化パスを 1 回走らせます
(refinement-only は不変)。ロールアウトの確認には、Claude Code で agentops の
スラッシュコマンド `/agentops:dream audit` を入力します。`audit` は提案を staging に出力し、
実メモリを変更しません。

ログ: `~/.claude/agentops/dream.log` / 状態: `~/.claude/agentops/state/<key>/` /
audit 出力: `~/.claude/agentops/staging/<key>/`。

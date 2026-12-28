# devflow-jump（`j` / `rs`）設計書（確定版）

## 1．概要と目的

`devflow-jump` は，大量のプロジェクト・worktree 間の移動（`j`）と，複数 AI CLI（Claude Code / Codex CLI / Antigravity CLI）のセッション復帰（`rs`）を 1〜2 打鍵へ圧縮する超軽量 Swift 6 ネイティブ CLI スイッチャーである．

### 解決する課題

- `.zsh_history` において `cd`（169回）と `claude --resume` / `codex resume` / `agy --conversation=...`（計25回）が最頻出しており，毎日何度も「どの worktree か」「どの AI CLI で作業していたか」を思い出す認知負荷が発生している．
- 汎用的なディレクトリ移動ツールは「今 AI が稼働中か」「直近で resume 対象があるか」「未コミット差分があるか」という開発文脈を知らない．
- スリープ切断や OOM kill 後にセッション JSONL 末尾が破損して `--resume` が失敗したり，別タブで同一セッションを二重起動して履歴を破壊したりする事故が起きうる．

### 設計原則と確定方針

- **実装言語・構成**：独立リポジトリ，**Swift 6 ネイティブ CLI（SwiftPM，外部依存ゼロ）** ＋ `.zshrc` の薄いシェル関数（約 15 行）．起動から初期描画まで数ミリ秒の即応性を実現する．
- **選択 UX**：外部ツール（`fzf` 等）に依存せず，**Swift 6 内蔵の極薄 TUI（POSIX `termios` raw mode）** で 1〜2 文字のインクリメンタル絞り込み＋上下キー / 数字キー＋`Enter` で即確定できる．
- **MVP 対応 CLI**：`claude`（`claude --resume <id>`），`codex`（`codex resume <id>`），`agy`（`agy --conversation=<id>`）の3種を MVP 対応とし，残りの `gemini` / `copilot` は `devflow/sessions/*.json` 経由で後から拡張可能な設計にする．
- **安全デフォルト**：JSONL 修復前は必ず `.bak.<timestamp>` へ退避，二重起動は `flock` でブロック，30MB 超の巨大セッションは事前警告．
- **絵文字禁止・コード規約準拠**：2スペースインデント，camelCase，日本語コメント，定数化，明示的エラーハンドリング．

## 2．共通 `devflow` 契約との接続

- **読み取り元**：
  - `~/.local/state/devflow/sessions/<key>.json`（稼働中・休止中・終了済みセッション一覧）
  - `~/.local/state/devflow/worktrees.json`（`wt-gc` が生成する全 worktree の dirty 状態・ブランチ情報）
  - ローカルセッション記録（`~/.claude/`，`~/.codex/`，`agy` セッション保存領域）
- **排他ロック**：`~/.local/state/devflow/locks/<sessionId>.lock`（POSIX `flock(LOCK_EX | LOCK_NB)`）
- **`Subghost` 連携**：`devflow-jump recent --json` が返す `state != "run"` 上位 3〜5 件を `Subghost` がノッチ下部「Recent」へ表示し，1クリックで同一の復帰コマンドを実行する．

## 3．CLI・シェル関数インターフェース

親シェルのカレントディレクトリ変更と `exec` を行うため，TUI 描画とキー入力は `/dev/tty`（または stderr）で行い，確定した実行命令のみを stdout へ 1 行出力して `.zshrc` 関数が評価する．

```text
j  [query]                 # 優先順位付き worktree ジャンプ（稼働中タブがあれば既存タブへフォーカス）
rs [query]                 # claude / codex / agy 横断のセッション即復帰
devflow-jump recent --json # Subghost 向け Recent 候補（3〜5件）を JSON 出力
```

### 極薄 TUI 操作仕様（raw mode，外部依存ゼロ）

- 起動直後に上位候補（既定最大 10 件）をインライン描画する（フルスクリーン代替バッファは使わず，終了時に描画行をクリアして端末履歴を汚さない）．
- キー操作：文字入力でインクリメンタル絞り込み（部分一致＋パス末尾優先），`↑`/`↓` または `Ctrl-P`/`Ctrl-N` で移動，`1`〜`9`（検索語が空のとき）または `Enter` で確定，`Esc` / `Ctrl-C` でキャンセル．
- `query` 引数で候補が 1 件に一意確定した場合は TUI を開かず即座に命令を出力する．

## 4．優先順位付けアルゴリズム

`j` の候補は次の 4 階層で決定論的にソートする．

1. **Tier 1（稼働中 AI）**：`sessions/<key>.json` で `state` が `run` または `wait`（`kill(pid, 0)` で生存確認済み）．確定時は新規 `cd` ではなく `FOCUS <key>` を出力し，`pane-ctl focus`（非対応端末時は現在タブで `CD <path>` へフォールバック）を実行する．
2. **Tier 2（直近 24 時間以内の resume 対象）**：終了・休止済みセッションを `updatedAt` 降順．
3. **Tier 3（dirty worktree）**：`worktrees.json` で `dirty == true` の worktree．
4. **Tier 4（通常更新順）**：`worktrees.json` の全 worktree を更新日時降順．

## 5．安全性強化（resume 保護）

1. **JSONL 末尾破損チェック＆自動退避修復**
   - `rs` 確定直前に，対象セッション JSONL の末尾 64KB（`TAIL_INSPECT_BYTES = 65536`）を読み，最終行の JSON 構文を検証する．
   - 不完全行を検知した場合，元ファイルを `<file>.bak.<timestamp>` へコピー退避したうえで，破損末尾行のみを切り詰めて正常状態へ復元してから CLI を起動する．
2. **同一セッション二重起動防止（`flock`）**
   - `~/.local/state/devflow/locks/<sessionId>.lock` に対してノンブロッキング排他ロック（`LOCK_EX | LOCK_NB`）を取得する．
   - 競合時は起動を中止し，既存 PID とタブ情報を表示してフォーカス移動を誘導する．
3. **巨大セッション警告**
   - JSONL ファイルサイズが `MAX_SESSION_BYTES = 30 * 1024 * 1024`（30MB）を超える場合，コンテキスト爆発と 429 連鎖を防ぐため警告を表示し，`[r]esume / [n]ew` の確認を挟む．

## 6．ファイル構成（SwiftPM 外部依存ゼロ）

```text
devflow-jump/
├── DESIGN.md
├── Package.swift                    # swift-tools-version: 6.0，外部依存ゼロ
├── Sources/
│   └── DevflowJump/
│       ├── Main.swift               # j / rs / recent サブコマンド振り分け
│       ├── Ranker.swift             # 4階層優先順位アルゴリズム
│       ├── SessionCollector.swift   # claude / codex / agy + devflow/sessions 統合読取
│       ├── SessionGuard.swift       # JSONL 末尾検証・自動退避修復・flock・30MB警告
│       └── InlineTUI.swift          # POSIX termios raw mode 極薄 TUI（/dev/tty 操作）
├── shell/
│   └── devflow-jump.zsh             # .zshrc から source する j() / rs() 関数
├── Tests/
│   └── DevflowJumpTests/
│       └── DevflowJumpTests.swift
└── install.sh                       # swift build -c release 後に ~/.local/bin/devflow-jump へ配置
```

## 7．段階的 MVP 実装計画

- **Step 1**：`Ranker` と `InlineTUI`（raw mode インクリメンタル絞り込み）および `j()` シェル関数を実装する．
- **Step 2**：`SessionCollector`（`claude` / `codex` / `agy` の3種対応）と `rs()` シェル関数を実装する．
- **Step 3**：`SessionGuard`（JSONL 末尾修復・`flock`・30MB 警告）と `recent --json` 出力を追加する．

## 8．検証テストケース

1. **優先順位・絞り込みテスト**：Tier 1〜4 が混在するデータで厳密な優先順に並び，一意クエリ指定時は TUI を開かず即座に `CD` / `FOCUS` 命令を返すこと．
2. **JSONL 末尾修復テスト**：末尾に不完全な JSON 断片を追記したダミーファイルに対し，`.bak.<timestamp>` 退避と正常行までの切り詰めが行われ，復帰コマンドが生成されること．
3. **二重起動防止テスト**：同一 `sessionId` で2プロセス同時に `rs` を実行した際，後続が `flock` で確実にブロックされること．

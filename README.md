# devflow-jump

プロジェクト間の移動（`j`）と，AI CLI のセッション復帰（`rs`）を 1〜2 打鍵で行う，macOS 用のコマンドです．「どのディレクトリで，どの AI と作業していたか」を思い出さなくても，最近の作業から順に選べます．Swift 6 だけで書かれており，外部ライブラリは使いません．

> A tiny macOS CLI that jumps between projects and git worktrees (`j`) and resumes Claude Code / Codex CLI / Antigravity CLI sessions (`rs`). Written in Swift 6 with no dependencies. The UI and documentation are in Japanese.

```text
% rs
rs>
> 1 claude      ~/Projects/web-shop  0分前
  2 claude      ~/Projects/web-admin  0分前
  3 claude      ~/Projects/notes  0分前
  3 件中 1〜3 件目を表示
```

## 必要な環境

- macOS 14 以上
- zsh（`j` と `rs` は zsh の関数です．bash と fish には対応していません）
- Swift 6 以上（Xcode 16 以降，または同じ世代の Command Line Tools）．ビルドを確認したのは Swift 6.3.3 と 6.4.4 です
- `rs` を使う場合は，`claude`（Claude Code），`codex`（Codex CLI），`agy`（Antigravity CLI）のいずれか

`j` だけなら，AI CLI が無くても使えます．

## 導入

```sh
git clone https://github.com/HR0101/devflow-jump.git
cd devflow-jump
./install.sh
```

`install.sh` はその場でビルドし，次の2つを配置します．`~/.zshrc` は書き換えません．

- `~/.local/bin/devflow-jump`
- `~/.local/share/devflow/devflow-jump.zsh`

最後に，`~/.zshrc` へ追加する行が表示されます．追加してから新しいターミナルを開くと，`j` と `rs` を使えます．`~/.local/bin` に `PATH` が通っていない場合は，次のように `export` の行も表示されます．

```sh
export PATH="$HOME/.local/bin:$PATH"
source "$HOME/.local/share/devflow/devflow-jump.zsh"
```

プロジェクトの置き場所は `~/Projects` を既定としています．別の場所に置いている場合は，`~/.zshrc` に次の行も追加してください（複数は `:` で区切ります）．

```sh
export DEVFLOW_ROOTS="$HOME/src:$HOME/work"
```

`rs` は macOS 標準の `/usr/bin/rs`（表の整形コマンド）と同じ名前です．標準のほうを使うときは `command rs` と入力してください．autojump のように `j` を定義するツールを使っている場合は，`~/.zshrc` で後から読み込んだほうが有効になります．

### 更新と削除

更新するときは，`git pull` の後にもう一度 `./install.sh` を実行します．削除するときは，`~/.zshrc` から追加した行を消し，次を実行します．

```sh
rm ~/.local/bin/devflow-jump ~/.local/share/devflow/devflow-jump.zsh
```

## 使い方

| コマンド | 動作 |
| --- | --- |
| `j [検索語]` | 稼働中の AI，24 時間以内のセッション，未コミット差分のある worktree，その他の worktree，`~/Projects` 以下のプロジェクトと過去のセッションの場所の順に候補を出して移動します |
| `rs [検索語]` | `claude`，`codex`，`agy` のセッションを新しい順に出して復帰します．`rs .` で，今いる場所とその下のものだけに絞れます |
| `devflow-jump recent --json` | 最近のセッションを最大 5 件，復帰できるものを先にして JSON で出力します |

検索語で候補が 1 件に決まると，選択画面を開かずに実行します．複数あるときは，名前が検索語と同じものを先頭に出します．選択画面では，文字入力で絞り込み，`↑` `↓`（または `Ctrl-P` `Ctrl-N`）で移動，`Enter` または数字で確定，`Esc` か `Ctrl-C` で中止します．10 件を超える分は `↓` で送れます．中止した場合やシグナルで終了した場合も，端末の設定は元へ戻します．`j` では，今いる場所は最後に出します．

## 復帰時の安全確認

`rs` は `devflow-jump launch` を通して CLI を起動します．確認は次の順に行います．

1. 同じセッションのロックを取得します．取得できなければ中止します．ロックは CLI が終了するまで続きます．
2. `rs` 以外から起動された同じセッションが動いていないかを，`~/.claude/sessions` と `devflow/sessions` で調べます．
3. `codex` が自分で持つロックから，別のプロセスが同じセッションを開いていると分かった場合は，続けるかを尋ねます．常駐プロセスが画面を閉じた後もロックを持つ場合に備え，中止はしません．続ける場合，記録の修復は行いません．
4. 記録が 30MB を超える場合は，`[r]esume / [n]ew` を尋ねます．判断の参考に，最後に会話を圧縮した後の記録の量も表示します．
5. 記録の最終行が壊れていれば，`<file>.bak.<日時>` へ退避してから，その行だけを切り詰めます．

## 探す場所

| 対象 | 場所 |
| --- | --- |
| `claude` | `~/.claude/projects/*/*.jsonl` と，起動中の一覧 `~/.claude/sessions/*.json` |
| `codex` | `~/.codex/sessions/**/*.jsonl` と，題名の一覧 `~/.codex/session_index.jsonl`，使用中を示すロック `~/.codex/thread-writer-locks/*.lock` |
| `agy` | `~/.gemini/antigravity-cli/history.jsonl` と `conversations/<ID>.db`（または `.pb`） |
| 共通の記録 | `~/.local/state/devflow/sessions/*.json` と `worktrees.json` |
| プロジェクト | `~/Projects` の直下すべてと，3 階層目までにある Git の作業ツリー．そこから作られた worktree は，別の場所にあっても対象です |

## 移動したプロジェクトのセッション

プロジェクトを移動して元の場所が無くなったセッションは，同じ名前のプロジェクトを探し，今の場所で復帰します．名前による推定なので，一覧には `旧：~/元の場所` も出します．同じ名前が複数ある場合や，記録にある下の階層が今の場所に無い場合は，推測せずに除きます．除いた件数は，検索語に一致する候補が無いときに表示します．

`claude --resume <ID>` は，起動した場所に対応するフォルダの記録しか探しません．そのため，移動後のセッションでは ID の代わりに記録ファイルの場所を渡します．記録の複製や移動はしません．この方法は Claude Code 2.1.358 で確かめました．`agy` は ID を渡して今の場所で起動しますが，実際のセッションではまだ試していません．

## 制約

- 各 CLI が内部で使う記録を読んでいるため，CLI の更新で形式が変わると，セッションが一覧に出なくなることがあります．
- `agy` の会話は SQLite に保存されるため，大きさの確認と末尾修復の対象外です．
- `rs` を通さずに起動した `agy` は，`devflow/sessions` に記録が無い限り検知できません．
- `claude -p` や `codex exec` などの自動実行と，サブエージェントのセッションは候補に出しません．

## 任意の連携

次の2つは，あれば使う外部の仕組みです．どちらも一般には配布していませんが，無くても `j` と `rs` は動きます．

- `~/.local/state/devflow/worktrees.json`：worktree の一覧と，未コミット差分の有無です．無い場合，差分のある worktree を優先する並べ替えは働きません．
- `pane-ctl`：稼働中のセッションがある既存タブへ移動するコマンドです．無い場合は，現在のタブでそのディレクトリへ移動します．この連携はまだ実際に試していません．

## 環境変数

プロジェクトの置き場所は `DEVFLOW_ROOTS` で変更できます（複数は `:` で区切ります）．セッションの参照先は `DEVFLOW_STATE_DIR`，`DEVFLOW_CLAUDE_DIR`，`DEVFLOW_CODEX_DIR`，`DEVFLOW_AGY_DIR` で変更できます．`claude` と `codex` の参照先を変えると，`rs` で起動する CLI にも同じ場所を伝えます．配置先は `DEVFLOW_BIN_DIR` と `DEVFLOW_SHELL_DIR` で変更できます．

`rs` で起動する CLI に毎回付ける引数は，`DEVFLOW_CLAUDE_ARGS`，`DEVFLOW_CODEX_ARGS`，`DEVFLOW_AGY_ARGS` に空白区切りで指定できます．既定では何も付けません．

```sh
export DEVFLOW_CODEX_ARGS="--sandbox workspace-write --ask-for-approval on-request"
```

`--dangerously-skip-permissions` のように確認を省く引数を指定すると，`rs` で復帰するすべてのセッションが確認なしで動きます．指定しないことをすすめます．

## テスト

```sh
swift test
```

テストは一時ディレクトリだけを使い，実際のセッション記録には触れません．`DEVFLOW_TEST_CRASH=1` を付けると，異常終了したときの端末の復元も試します．この場合だけ，macOS が `~/Library/Logs/DiagnosticReports` にクラッシュレポートを残します．

設計の詳細は [DESIGN.md](DESIGN.md) にあります．これは最初の実装前に書いたもので，その後に加えた機能はこの README にだけ書いています．

## ライセンス

[MIT License](LICENSE)

# harness

Claude Code と Codex に**いつも効かせる決まり**と、それを**仕組みで守らせる部分**を置く。

場面ごとのやり方（スキル）は [skills](https://github.com/finalize/skills) に置き、ここには置かない。
スキルは呼ばれたときだけ読まれる。ここに置くのは、呼ばれなくても毎回効くもの。

## 置き場所の分担

```
instructions/claude.md   ← Claude Code だけの決まり。~/.claude/CLAUDE.md が @ で読み込む（install.sh が1行足す）
instructions/common.md   ← どのエージェントにも効かせる決まり。claude.md が読み込み、~/.codex/AGENTS.md はここへの symlink
plugin/                  ← Claude Code のプラグイン（フック）。~/.claude/settings.json の env.CLAUDE_CODE_PLUGIN_DIRS で指して読ませる
```

**マーケットプレイスには出さない。** プラグインはフォルダを指して読ませる（[mods](https://github.com/finalize/mods) と同じ）。
写されずにその場で読まれるので、skills と同じく、**main の作業ツリーの中身が、そのまま全部のセッションに効く**。
直す作業は `git worktree` でやり、main に入れてから `git pull` する。

プラグインに入れないもの。

- **常に読む指示。** プラグインの中の `CLAUDE.md` は読まれない（Claude Code の文書の記述）。だから `CLAUDE.md` から読み込む
- **`settings.json` の中身。** Claude Code 自身が書き込むファイル（`/model` の保存先など）。`install.sh` が触るのは `env.CLAUDE_CODE_PLUGIN_DIRS` の1つだけ。
  新しい Mac で最初に入れる分は、dotfiles（非公開）の `claude/` に置く

## 入れる

前提は Claude Code（`CLAUDE_CODE_PLUGIN_DIRS` を読む v2.1.280 以降）、`jq`、bash。Codex は入っていれば配線する。
スクリプトは macOS（bash 3.2 と BSD の道具）で動かしている。

```sh
git clone git@github.com:finalize/harness.git    # 置き場所はどこでもよい
./harness/install.sh
```

新しいセッションから効く。

初めて入れるときは、`~/.claude/CLAUDE.md` に手で書いてあった決まりのうち、`instructions/` に移したものを消す。
`install.sh` はほかの行に触らないので、消さないと同じ決まりが2回載る。

新しい Mac を作る手順、Homebrew の一覧、Claude Code のいつもの設定は、dotfiles（非公開）に置く。

### 更新するとき

```sh
git pull --ff-only
./install.sh
```

リポジトリを別の場所へ移したときも、移した先で `install.sh` を流す。古い場所を指す行と symlink を外して、張り直す。

### 外すとき

- しばらく止める：`~/.claude/settings.json` の `enabledPlugins` に `"harness@inline": false` を書く（フックだけが止まる）
- やめる：`CLAUDE.md` の読み込みの行、`CLAUDE_CODE_PLUGIN_DIRS` の `plugin/`、`~/.codex/AGENTS.md` の symlink を消す

## フック

| フック | 何をするか | 元の決まり |
|---|---|---|
| PreToolUse：`guard-env-read.sh` | `.env` の値が出力に出るコマンドと、`.env` を開く・探す操作を止める。見本（`.example` など）と、値を出さない使い方は通す | なし（スクリプトの先頭に書いてある） |
| PreToolUse：`guard-force-push.sh` | `git push --force` と `-f` を、確認の画面に落とす。`--force-with-lease` は通す | なし（同じ） |
| Stop：`verify-gate.sh` | コードを変えたのに、テストも型検査も lint も流さずに終えようとしたら、1つのセッションで1度だけ止める | なし（同じ） |
| Stop：`require-codex-review.sh` | コードを変えたのに、そのあと `ask-codex` で Codex にレビューを頼まずに終えようとしたら止める。Bash で変えたファイルと、サブエージェントが変えたファイルも数える。省いてよい変更なら、Claude が行の頭に「レビューを省く: 理由」と書いて終えられる（そこまでの変更では、もう止めない） | `claude.md` の「Codex によるレビュー」 |

何を数え、何がすり抜けるかは、スクリプトの先頭に書いてある。

前に `~/.claude/hooks/` に同じ名前のフックを置いていた Mac では、`~/.claude/settings.json` の `hooks` からその3つを消す（残すと2回動く）。

## 足すとき

- **文章の決まりを足す前に、フックにできないかを見る**（`prevent-repeated-mistakes`）。文章は守られるかが Claude 次第で、フックは毎回効く
- どのエージェントにも効かせるものは `common.md`、Claude Code だけのものは `claude.md` に書く
- `common.md` は `ask-codex` から呼ぶ Codex にも載る（2026-12-20 に `ask.sh` 経由で確かめた）。レビュー役に載っても害のないことだけを書く
- 案件の名前、チケットや PR の番号、受け取ったデータの場所は書かない

## テスト

```sh
tests/run.sh
```

偽の HOME と偽のセッション記録で流す。本物の `~/.claude`・`~/.codex` には触らず、モデルも呼ばない。
手元に `claude` があれば、プラグインの形も `claude plugin validate` で見る（CI では飛ばす）。

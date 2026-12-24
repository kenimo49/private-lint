# private-lint

![上流から流れてくる名札の群れが水門ゲートで堰き止められ、下流には澄んだ水だけが流れるイラスト](docs/images/hero.jpg)

**止める経路と、名前の一覧を repo に置かない仕組みの図は紹介ページに: [kenimoto.dev/ja/products/private-lint/](https://kenimoto.dev/ja/products/private-lint/?utm_source=github&utm_medium=readme&utm_campaign=private-lint)**

commit / push の前に、個人名・プライベートな名前（家族名、私用メール、社内ドメイン等）の混入を検出するgitフックゲート。2026-08-02のclaude-shift公開時に実アカウント名・実メールが公開露出した事故の再発防止として作成。

## 設計原則

**検出パターン（実名リスト）はそれ自体が機密**。だからリポジトリには一切置かず、マシンローカルにだけ置く:

```
~/.config/private-lint/patterns    # 1行1 ERE、# コメント可。どのrepoにもcommitしない
~/.config/private-lint/identities  # 1行1 ERE、# コメント可。commit author の user.email を照合する「許可リスト」
```

`identities` は `patterns` と役割が逆で、**denylist ではなく allowlist**（マッチするものだけ通す）。これは、repo に `git config user.email` が未設定のまま `git commit` すると、gitがグローバル or auto-detect した識別子（私用アドレス等）が公開履歴に混入する事故を防ぐため。両ファイルとも **未作成のマシンでは静かに素通し**（allowlist を配布無しでblockにすると全マシンで即死する）。有効行が1行も無い identities も素通し（stderr に通知だけ出す）。

repo側にcommitしてよいのは `.privatelintrc` のみ（公開されて無害な内容に限る）:

```
mode=block        # block | warn | off  (デフォルト: warn)
allow=<ERE>       # 誤検出の除外。複数行可。「公開してよい語」だけ書くこと
```

| mode | 挙動 |
|---|---|
| `block` | 検出したらcommit/pushを中止。公開repoはこれ |
| `warn` | 検出しても続行、警告のみ。rc未設置repoのデフォルト |
| `off` | 完全素通し。実名が本来業務のrepo（日報・ナレッジ系）用 |

### 1行だけ意図的な語を通す (`private-lint:allow`)

その1行だけ意図的で自己文書化したい時は、行内（コード/文書のコメント）に `private-lint:allow` を書く。gitleaks の `gitleaks:allow` にならった行単位の例外指定。

```python
# ドキュメント用のサンプルなので通す
sample_email = "taro@example.co.jp"  # private-lint:allow
```

- 検査対象行そのものに `private-lint:allow` を含む行はパターン照合から除外される（`check --staged` / `--range` / `--new-branch` / `--message` と `audit` の内容行）
- 大文字小文字は区別する（`PRIVATE-LINT:ALLOW` では除外されない）
- 生成メタデータ行（`(filename)` / `(repo-name)` / `(remote-url)` / `(push-dest)`）には適用しない（repo名やremote URLにマーカーを同居させる迂回を塞ぐ）
- 除外が発生すると stderr に `(inline-allow で除外: N行)` が出る（黙って通すと存在に気付けないため、検出ゼロでも表示する）

**`allow=` との使い分け:** `.privatelintrc` の `allow=` はrepo全体に効く ERE で、公開されて無害な語を集中管理するのに向く（誤検出の恒久除外）。`private-lint:allow` は「この1行だけ意図的」を該当行に自己文書化するもので、`allow=` を広げすぎたくない場面向け（`allow=` を EREで書いたら他所の行まで巻き込む・意図が該当行に残らない、を避ける）。

## チェック観点 — 実名が漏れる7つの経路

「diffを検査すれば終わり」ではなかった。手持ちの公開repo 25個に展開する過程で、diff以外の経路から実物の混入が見つかっている。経路ごとに置いたゲートの一覧:

| # | 観点 | 止める場所 | 見るもの |
|---|---|---|---|
| 1 | stagedの差分 + ファイル名 | pre-commit | staged追加行と、stagedパス名（スクリーンショットの保存名に人名が入るケース） |
| 2 | コミットメッセージ | commit-msg | メッセージ本文の各行（`git commit -m "○○さんの指摘を修正"` を止める）。コメント行は `#` 決め打ちでなく `core.commentChar` を見る |
| 3 | pushされる範囲の差分 | pre-push | リモート未到達コミット範囲の差分+ファイル名。新規ブランチは `--not --remotes` でリモート未到達コミット全体 |
| 4 | push先そのもの | pre-push | remote名とURL。repo名に契約先名が入ったままだと、中身をいくら検査しても素通りする |
| 5 | author identity | pre-commit | `git var GIT_AUTHOR_IDENT` で解決した実効email（`GIT_AUTHOR_EMAIL` / `--author` の上書きも拾う）を `identities` 許可リストと照合。未設定も違反扱い |
| 6 | 既に履歴に入っているもの | `audit`（公開前に手動実行） | 全履歴の差分・全ファイル名・repo名・remote URL・現HEAD。フックは「これから入るもの」専用で、ここには無力 |
| 7 | 例外機構の迂回口 | 設計 | `allow=` / `private-lint:allow` / audit-ignore の適用範囲を1段狭く絞る（生成メタデータ行には行内マーカー不適用、baselineは履歴検出のみ、等） |

- 照合はすべて大文字小文字無視のERE
- 倒し方は場面で逆にしてある。ゲート（観点1-5）はパターン未設定なら**素通し**（壊れたフックで他人の作業を止めない）、監査（観点6）はパターン未設定なら**exit 2**（監査した気になって公開するのが最悪ケース）
- 観点4・5・6は導入時に実物の混入を検出した実績がある（想定上の脅威ではない）

## セットアップ

```bash
# 1. パターンファイルを作る（このrepoには絶対にcommitしない）
mkdir -p ~/.config/private-lint
$EDITOR ~/.config/private-lint/patterns

# 2. 対象repoにフックを導入（既存hookがあれば先頭挿入で共存=既存hookの早期exitに迂回されない、冪等）
./private-lint install ~/repos/<repo>
# hook本体を更新したい既存導入repoは --refresh で最新内容に置き換え（マーカー外の行は保全）
./private-lint install --refresh ~/repos/<repo>

# 3. 公開repoならmodeをblockに
echo "mode=block" > ~/repos/<repo>/.privatelintrc
cd ~/repos/<repo> && git add .privatelintrc && git commit -m "chore: private-lint mode=block"
```

### 新規clone/initへの自動導入 (install-template)

既存の全repoに `install` を撃ってしまうと、将来cloneするrepoで入れ忘れが起きる。それを塞ぐため、git 標準の `init.templateDir` に hook を仕込んでおくと、以後 `git clone` / `git init` する全repoに自動で hook がコピーされる。

```bash
./private-lint install-template               # デフォルトは ~/.git-templates/private-lint
./private-lint install-template <dir>         # 場所を指定
./private-lint install-template <dir> --force # init.templateDir が別の値の時に上書き
./private-lint install-template <dir> --refresh # 既存template hookのマーカーブロックを最新内容に置き換え
```

挙動:

- `<dir>/hooks/pre-commit` / `<dir>/hooks/commit-msg` / `<dir>/hooks/pre-push` に private-lint 呼び出しを生成 (実行bit付与)
- `git config --global init.templateDir` を設定 (未設定なら設定、自分と同じなら「設定済み」で正常終了、別の値なら非0で終了しつつ元の値は保持)
- 冪等: 同じ引数で何度実行してもよい。既存hookがあってもマーカーブロック追記で共存 (`install` と同じ方式)
- `init.templateDir` が別の値の時は hook を書き込む前に非0で終了する (副作用なし)。同値判定は末尾スラッシュ等の表記揺れを正規化して行う

**テンプレ経由で入ったrepoは `.privatelintrc` が無いので `mode=warn` で動き出す** (検出しても block はしない、stderr に警告のみ)。公開repoでは別途 `mode=block` を書いて commit すること。`status` で現在の設定状態が確認できる。

## 使い方

```bash
./private-lint check --staged                       # pre-commit相当を手動実行
./private-lint check --identity                     # 有効な git user.email が identities に合致するか (pre-commit 先頭で自動実行)
./private-lint check --range A..B                   # 範囲検査
./private-lint check --message <file>               # commit-msg相当を手動実行
./private-lint check --push-dest <name> <url>       # push先 remote 名/URL の検査 (pre-push 先頭で自動実行)
./private-lint audit [<repo>]                       # 公開前一括監査 (全履歴+repo名+remote+HEAD)
./private-lint status [<repo>]                      # 有効mode・hook導入状態・パターン数
PRIVATE_LINT=off git commit ...                     # 一時無効化（--no-verifyでも可）
```

## repo公開前の一括監査 (audit)

`check` は commit/push の入口で新規混入を止めるゲートで、**既に履歴に入っているもの・repo名・remote URL・現HEAD全体**は対象外。外部公開 (public化・fork公開・ミラー先追加・アーカイブ配布) の前にはそれらを含めた全部を見る監査が別途必要で、それが `audit`。従来 publish-repo 手順で手動 `git log --all -p | grep ...` を叩いていたものの置き換え。

```bash
./private-lint audit                # カレントrepo
./private-lint audit ~/repos/<repo> # 別repoを検査
```

検査対象と検出源プレフィックス:

- `(history <sha7>) file:line:` — `git log --all -p -U0` の追加行 (全ブランチ・全履歴、コミットSHA短縮付き)
- `(filename)` — `git log --all --name-only` のファイル名 (全ブランチ・全履歴)
- `(repo-name)` — toplevel の basename (契約先名がディレクトリ名に残ったまま公開する事故対策)
- `(remote-url)` — `git remote -v` に設定されている remote URL 行（`insteadOf` 展開後の実接続先までは見ない）
- `(worktree) file:` — 現HEADの全ファイル内容 (履歴の差分に出ない大きな添付でも押さえる)

出力の最後にサマリ行 (`検査コミット数=N 検出件数=M`)。

**監査範囲の限界**（「全部見た」と思い込まないこと）:

- 履歴は **参照されている履歴のテキスト差分** が対象。バイナリblobの中身・reflogにのみ残るコミット・dangling objectは見ない（ファイル名は履歴全体で見る）
- 現在形は **tracked ファイルのみ**。未追跡ファイルは対象外（公開されるのはgit管理下の内容という前提）
- submodule の中身は見ない（gitlinkのパス名のみ）。submodule側は個別に audit を実行する

`check` との違い:

| | check | audit |
|---|---|---|
| 対象 | staged / range / message / push-dest | 全履歴 + repo名 + remote + HEAD |
| mode / rc | `.privatelintrc` の `mode=` を尊重 (block / warn / off) | 無視。検出があれば常に非0 |
| `PRIVATE_LINT=off` | 素通し | 無視 |
| patterns 未設定 | 素通し (hookを壊さないため) | exit 2 + stderr 通知 (監査した気になるのが危険) |
| `allow=` | 適用 | 適用 |

履歴の書き換え・修復はしない (検出のみ)。ヒットした場合は履歴書き換え or GitHub Support 案件。

### 既知検出の黙認 (audit-ignore)

「既に公開済みで履歴書き換えはしない」と判断済みの `(history)` 検出は指紋ファイルで黙認できる (gitleaks の `.gitleaksignore` / detect-secrets baseline に相当)。同じ既知検出が毎回のauditに出続けて新規検出が埋もれる ("オオカミ少年" 化) のを防ぐため。

```
~/.config/private-lint/audit-ignore    # 1行1指紋、# コメント・空行可
```

指紋の書式は `<sha7以上>:<file>`（SHAは **full SHAへの前方一致**。7桁で衝突が不安なら桁を増やせばよい。fileは完全一致）:

```
# 例: 過去の公開済みリークをここで黙認
abcdef1:docs/legacy.md
1234567890ab:src/old.py
```

- **repoにはcommitしない**。黙認リスト自体が「ここに機密が入っている」というポインタになる (`patterns` と同じ思想でマシンローカルにだけ置く)
- **行番号は含めない**。rebase / cherry-pick で行番号は容易にズレるため、指紋は「どのコミットの・どのファイル」までに留める
- 適用対象は `(history <sha7>)` 検出のみ。`(repo-name)` / `(remote-url)` / `(worktree)` は現在進行形の露出なので baseline で黙認させない (混入を放置する運用に倒さないため)
- 一致で除外されたら summary 末尾に `(baseline で黙認: N件)` が出る (黙って通すと存在に気付けない)
- テスト隔離用に env override `PRIVATE_LINT_AUDIT_IGNORE` を尊重

## テスト

```bash
bash tests/run.sh
```

## 運用メモ

- 誤検出したら `.privatelintrc` の `allow=` に入れる前に「その語は本当に公開してよいか」を考える。allowはrepoにcommitされ公開される
- パターンには短い語を入れるとき `\b` を付ける（例: 4文字の固有名詞は英単語の部分一致で誤爆する）
- 履歴に入ってしまった後の検出はこのツールの範囲外（履歴書き換え or GitHub Support案件）。**入る前に止める**のが役割

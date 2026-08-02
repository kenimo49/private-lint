#!/usr/bin/env bash
# private-lint のテスト。一時ディレクトリに隔離repo+隔離patternsを作って検証する。
set -uo pipefail

PL="$(cd "$(dirname "$0")/.." && pwd)/private-lint"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# グローバルgit設定をスクリプト全体で隔離する。実マシンに init.templateDir が
# 設定されていると new_repo() の git init が本物のhookを拾い、fixtureパターンの
# commitがblockされて自爆する (install-template 有効化直後に実際に起きた)
export GIT_CONFIG_NOSYSTEM=1
export GIT_CONFIG_GLOBAL="$TMP/gc-default"
: > "$GIT_CONFIG_GLOBAL"

export PRIVATE_LINT_PATTERNS="$TMP/patterns"
cat > "$PRIVATE_LINT_PATTERNS" << 'EOF'
# テスト用パターン
secretname
taro@example\.co\.jp
EOF

# 既存テストの new_repo は user.email = t@example.com を使う。identity 検査を
# 素通させるためデフォルトの許可リストに含めておく (identity 特化テストは個別に上書きする)。
export PRIVATE_LINT_IDENTITIES="$TMP/identities"
cat > "$PRIVATE_LINT_IDENTITIES" << 'EOF'
# テスト用 identities
^t@example\.com$
EOF

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "ok $((PASS+FAIL)) - $1"; }
fail() { FAIL=$((FAIL+1)); echo "NOT ok $((PASS+FAIL)) - $1"; }

new_repo() {
  local d="$TMP/$1"
  mkdir -p "$d" && cd "$d"
  git init -q
  git config user.email t@example.com && git config user.name t
  git commit -q --allow-empty -m init
  echo "$d"
}

# 1. block: staged追加行にパターン → exit 1
cd "$(new_repo r1)"
echo "mode=block" > .privatelintrc
echo "contact secretname here" > a.txt && git add a.txt .privatelintrc
if ! "$PL" check --staged >/dev/null 2>&1; then ok "block mode blocks staged hit"; else fail "block mode blocks staged hit"; fi

# 2. warn (デフォルト): 検出しても exit 0、stderr に警告
cd "$(new_repo r2)"
echo "contact secretname here" > a.txt && git add a.txt
err="$("$PL" check --staged 2>&1 >/dev/null)"; rc=$?
if [ $rc -eq 0 ] && echo "$err" | grep -q secretname; then ok "warn mode passes with warning"; else fail "warn mode passes with warning (rc=$rc)"; fi

# 3. mode=off: 完全素通し
cd "$(new_repo r3)"
echo "mode=off" > .privatelintrc
echo "secretname" > a.txt && git add a.txt .privatelintrc
out="$("$PL" check --staged 2>&1)"; rc=$?
if [ $rc -eq 0 ] && [ -z "$out" ]; then ok "off mode is silent"; else fail "off mode is silent"; fi

# 4. allow= で除外
cd "$(new_repo r4)"
printf 'mode=block\nallow=secretname-public\n' > .privatelintrc
echo "this secretname-public is fine" > a.txt && git add a.txt .privatelintrc
if "$PL" check --staged >/dev/null 2>&1; then ok "allowlist suppresses match"; else fail "allowlist suppresses match"; fi

# 5. ファイル名自体のヒット
cd "$(new_repo r5)"
echo "mode=block" > .privatelintrc
echo "harmless" > "photo-secretname.png" && git add .
if ! "$PL" check --staged >/dev/null 2>&1; then ok "filename hit detected"; else fail "filename hit detected"; fi

# 6. patternsファイル未作成 → 素通し
cd "$(new_repo r6)"
echo "secretname" > a.txt && git add a.txt
if PRIVATE_LINT_PATTERNS="$TMP/nonexistent" "$PL" check --staged >/dev/null 2>&1; then ok "missing patterns file passes through"; else fail "missing patterns file passes through"; fi

# 7. install が hook を作り、再実行は冪等、既存hookは保持される
cd "$(new_repo r7)"
printf '#!/usr/bin/env bash\necho existing-hook-ran >> hook.log\n' > .git/hooks/pre-commit
chmod +x .git/hooks/pre-commit
"$PL" install . >/dev/null
"$PL" install . >/dev/null
n=$(grep -c ">>> private-lint >>>" .git/hooks/pre-commit)
if [ "$n" -eq 1 ] && grep -q "existing-hook-ran" .git/hooks/pre-commit && [ -x .git/hooks/pre-push ]; then
  ok "install idempotent + preserves existing hook"
else
  fail "install idempotent + preserves existing hook (markers=$n)"
fi

# 8. --range: コミット済み差分から検出
cd "$(new_repo r8)"
echo "mode=block" > .privatelintrc && git add .privatelintrc && git commit -qm rc
base=$(git rev-parse HEAD)
echo "mail: taro@example.co.jp" > b.txt && git add b.txt && git commit -qm add
if ! "$PL" check --range "$base..HEAD" >/dev/null 2>&1; then ok "range check catches committed hit"; else fail "range check catches committed hit"; fi

# 9. 大文字小文字を無視して検出
cd "$(new_repo r9)"
echo "mode=block" > .privatelintrc
echo "SecretName appears" > a.txt && git add .
if ! "$PL" check --staged >/dev/null 2>&1; then ok "case-insensitive match"; else fail "case-insensitive match"; fi

# 10. クリーンな変更は通る
cd "$(new_repo r10)"
echo "mode=block" > .privatelintrc
echo "nothing sensitive" > a.txt && git add .
if "$PL" check --staged >/dev/null 2>&1; then ok "clean staged passes"; else fail "clean staged passes"; fi

# 11. PRIVATE_LINT=off で一時無効化
cd "$(new_repo r11)"
echo "mode=block" > .privatelintrc
echo "secretname" > a.txt && git add .
if PRIVATE_LINT=off "$PL" check --staged >/dev/null 2>&1; then ok "PRIVATE_LINT=off bypasses"; else fail "PRIVATE_LINT=off bypasses"; fi

# 12. 実hook経由: git commit が block される / off で通る
cd "$(new_repo r12)"
echo "mode=block" > .privatelintrc
"$PL" install . >/dev/null
echo "secretname" > a.txt && git add .
if ! git commit -qm x >/dev/null 2>&1; then ok "pre-commit hook blocks real commit"; else fail "pre-commit hook blocks real commit"; fi
if PRIVATE_LINT=off git commit -qm x >/dev/null 2>&1; then ok "hook honors PRIVATE_LINT=off"; else fail "hook honors PRIVATE_LINT=off"; fi

# --- install-template のテスト。各ケースが自分専用の GIT_CONFIG_GLOBAL を指定する。

# 13. install-template が hooks/pre-commit と hooks/pre-push を実行可能で生成する
GC="$TMP/gc-t1" TDIR="$TMP/tpl1"
: > "$GC"
GIT_CONFIG_GLOBAL="$GC" "$PL" install-template "$TDIR" >/dev/null 2>&1
if [ -x "$TDIR/hooks/pre-commit" ] && [ -x "$TDIR/hooks/pre-push" ] \
   && grep -qF "private-lint" "$TDIR/hooks/pre-commit" \
   && grep -qF "private-lint" "$TDIR/hooks/pre-push"; then
  ok "install-template generates executable hooks"
else
  fail "install-template generates executable hooks"
fi

# 14. init.templateDir が隔離グローバルに設定される
val="$(GIT_CONFIG_GLOBAL="$TMP/gc-t1" git config --global init.templateDir 2>/dev/null || true)"
tdir_abs="$(cd "$TDIR" && pwd)"
if [ "$val" = "$tdir_abs" ]; then
  ok "install-template sets init.templateDir in isolated global"
else
  fail "install-template sets init.templateDir (got '$val' want '$tdir_abs')"
fi

# 15. 既に別の値が入っていて --force 無しは非0で終了、値は変わらない
GC="$TMP/gc-t2"
: > "$GC"
GIT_CONFIG_GLOBAL="$GC" git config --global init.templateDir "$TMP/pre-existing" >/dev/null 2>&1
if GIT_CONFIG_GLOBAL="$GC" "$PL" install-template "$TMP/tpl2" >/dev/null 2>&1; then
  fail "install-template refuses to overwrite without --force (exit was 0)"
else
  cur="$(GIT_CONFIG_GLOBAL="$GC" git config --global init.templateDir 2>/dev/null || true)"
  if [ "$cur" = "$TMP/pre-existing" ]; then
    ok "install-template refuses to overwrite without --force"
  else
    fail "install-template refuses to overwrite without --force (cur=$cur)"
  fi
fi

# 15b. --force なら上書き
if GIT_CONFIG_GLOBAL="$TMP/gc-t2" "$PL" install-template "$TMP/tpl2" --force >/dev/null 2>&1; then
  cur="$(GIT_CONFIG_GLOBAL="$TMP/gc-t2" git config --global init.templateDir 2>/dev/null || true)"
  tpl2_abs="$(cd "$TMP/tpl2" && pwd)"
  if [ "$cur" = "$tpl2_abs" ]; then ok "install-template --force overwrites"; else fail "install-template --force overwrites (cur=$cur)"; fi
else
  fail "install-template --force overwrites (exit non-zero)"
fi

# 16. 冪等: 同じ引数で2回目も exit 0
GC="$TMP/gc-t3"
: > "$GC"
GIT_CONFIG_GLOBAL="$GC" "$PL" install-template "$TMP/tpl3" >/dev/null 2>&1
if GIT_CONFIG_GLOBAL="$GC" "$PL" install-template "$TMP/tpl3" >/dev/null 2>&1; then
  ok "install-template idempotent on 2nd run"
else
  fail "install-template idempotent on 2nd run"
fi

# 17. E2E: 隔離環境で git init すると template hook がコピーされ、rc無しなので warn (exit 0 + stderr 警告)
GC="$TMP/gc-e2e"
: > "$GC"
GIT_CONFIG_GLOBAL="$GC" "$PL" install-template "$TMP/tpl-e2e" >/dev/null 2>&1
mkdir -p "$TMP/e2e-repo" && cd "$TMP/e2e-repo"
GIT_CONFIG_GLOBAL="$GC" git init -q
git config user.email t@example.com && git config user.name t
if [ -x .git/hooks/pre-commit ] && grep -qF "private-lint" .git/hooks/pre-commit; then
  echo "contact secretname here" > a.txt && git add a.txt
  err="$(GIT_CONFIG_GLOBAL="$GC" git commit -m x 2>&1)"; rc=$?
  if [ $rc -eq 0 ] && echo "$err" | grep -q secretname; then
    ok "template hook copied on git init and warns without rc"
  else
    fail "template hook E2E (rc=$rc err=$err)"
  fi
else
  fail "template hook copied to git init repo"
fi

# 18. status に init.templateDir 行が出る
cd "$(new_repo r18)"
out="$(GIT_CONFIG_GLOBAL="$TMP/gc-t1" "$PL" status . 2>&1)"
if echo "$out" | grep -q "^init.templateDir:"; then
  ok "status shows init.templateDir line"
else
  fail "status shows init.templateDir line (out=$out)"
fi

# 19. 既存の他人hookがあるtemplate dirでも破壊せずマーカー追記で共存する
GC="$TMP/gc-t4"
: > "$GC"
mkdir -p "$TMP/tpl4/hooks"
printf '#!/bin/sh\necho existing-hook\n' > "$TMP/tpl4/hooks/pre-commit"
chmod +x "$TMP/tpl4/hooks/pre-commit"
GIT_CONFIG_GLOBAL="$GC" "$PL" install-template "$TMP/tpl4" >/dev/null 2>&1
if grep -q "existing-hook" "$TMP/tpl4/hooks/pre-commit" && grep -qF "private-lint" "$TMP/tpl4/hooks/pre-commit"; then
  ok "install-template preserves existing hook and appends marker block"
else
  fail "install-template preserves existing hook and appends marker block"
fi

# 20. --force 無しの拒否時は hook を書き込まない (副作用なし)
GC="$TMP/gc-t5"
: > "$GC"
GIT_CONFIG_GLOBAL="$GC" git config --global init.templateDir "$TMP/pre-existing2" >/dev/null 2>&1
GIT_CONFIG_GLOBAL="$GC" "$PL" install-template "$TMP/tpl5" >/dev/null 2>&1
rc=$?
if [ $rc -ne 0 ] && [ ! -f "$TMP/tpl5/hooks/pre-commit" ] && [ ! -f "$TMP/tpl5/hooks/pre-push" ]; then
  ok "install-template refusal leaves no hooks behind"
else
  fail "install-template refusal leaves no hooks behind (rc=$rc)"
fi

# 21. 同値の別表記 (末尾スラッシュ) は「設定済み」として exit 0
if GIT_CONFIG_GLOBAL="$TMP/gc-t3" "$PL" install-template "$TMP/tpl3/" >/dev/null 2>&1; then
  ok "install-template treats trailing-slash same dir as already-set"
else
  fail "install-template treats trailing-slash same dir as already-set"
fi

# 22. スペースを含む dir でも動く
GC="$TMP/gc-t6"
: > "$GC"
GIT_CONFIG_GLOBAL="$GC" "$PL" install-template "$TMP/tpl with space" >/dev/null 2>&1
val="$(GIT_CONFIG_GLOBAL="$TMP/gc-t6" git config --global init.templateDir 2>/dev/null || true)"
if [ -x "$TMP/tpl with space/hooks/pre-commit" ] && [ "$val" = "$TMP/tpl with space" ]; then
  ok "install-template handles dir with spaces"
else
  fail "install-template handles dir with spaces (val=$val)"
fi

# --- commit-msg のテスト

# 23. check --message: block mode + パターンヒットで非0
cd "$(new_repo r23)"
echo "mode=block" > .privatelintrc && git add .privatelintrc && git commit -qm rc
msg="$TMP/r23-msg"; echo "fix bug for secretname" > "$msg"
if ! "$PL" check --message "$msg" >/dev/null 2>&1; then ok "check --message blocks in block mode"; else fail "check --message blocks in block mode"; fi

# 24. check --message: warn mode で 0 + stderr 警告
cd "$(new_repo r24)"
# rc 無し → デフォルト warn
msg="$TMP/r24-msg"; echo "note about secretname here" > "$msg"
err="$("$PL" check --message "$msg" 2>&1 >/dev/null)"; rc=$?
if [ $rc -eq 0 ] && echo "$err" | grep -q secretname; then ok "check --message warns in warn mode"; else fail "check --message warns in warn mode (rc=$rc)"; fi

# 25. check --message: # で始まる行はヒットしない
cd "$(new_repo r25)"
echo "mode=block" > .privatelintrc && git add .privatelintrc && git commit -qm rc
msg="$TMP/r25-msg"
{
  echo "clean subject line"
  echo ""
  echo "# secretname (git comment - should be ignored)"
  echo "# taro@example.co.jp too"
} > "$msg"
if "$PL" check --message "$msg" >/dev/null 2>&1; then ok "check --message ignores # comment lines"; else fail "check --message ignores # comment lines"; fi

# 26. install が commit-msg hook を導入し、E2E で git commit -m "<pattern>" が block される
cd "$(new_repo r26)"
echo "mode=block" > .privatelintrc && git add .privatelintrc && git commit -qm rc
"$PL" install . >/dev/null
if [ ! -x .git/hooks/commit-msg ] || ! grep -qF "private-lint" .git/hooks/commit-msg; then
  fail "install creates executable commit-msg hook"
else
  ok "install creates executable commit-msg hook"
  # 差分はクリーン (--allow-empty) で、メッセージにだけパターンを含めて block を確認
  if ! git commit --allow-empty -m "add secretname note" >/dev/null 2>&1; then
    ok "commit-msg hook blocks git commit -m with pattern"
  else
    fail "commit-msg hook blocks git commit -m with pattern"
  fi
fi

# 27. install 2回で commit-msg のマーカーブロックは1個のまま
cd "$(new_repo r27)"
"$PL" install . >/dev/null
"$PL" install . >/dev/null
n=$(grep -c ">>> private-lint >>>" .git/hooks/commit-msg)
if [ "$n" -eq 1 ]; then ok "install idempotent for commit-msg hook"; else fail "install idempotent for commit-msg hook (markers=$n)"; fi

# 28. install-template が commit-msg も生成する
GC="$TMP/gc-cm1" TDIR="$TMP/tpl-cm"
: > "$GC"
GIT_CONFIG_GLOBAL="$GC" "$PL" install-template "$TDIR" >/dev/null 2>&1
if [ -x "$TDIR/hooks/commit-msg" ] && grep -qF "private-lint" "$TDIR/hooks/commit-msg"; then
  ok "install-template generates commit-msg hook"
else
  fail "install-template generates commit-msg hook"
fi

# 29. status に commit-msg 行が出る
cd "$(new_repo r29)"
"$PL" install . >/dev/null
out="$("$PL" status . 2>&1)"
if echo "$out" | grep -q "^hook commit-msg: 導入済み"; then
  ok "status shows commit-msg hook line"
else
  fail "status shows commit-msg hook line (out=$out)"
fi

# 30. core.commentChar が # 以外の repo では、その文字がコメント扱い・# は本文扱い
cd "$(new_repo r30)"
echo "mode=block" > .privatelintrc && git add .privatelintrc && git commit -qm rc
git config core.commentChar ";"
msg="$TMP/r30-msg-a"
printf 'clean subject\n; secretname in comment\n' > "$msg"
if "$PL" check --message "$msg" >/dev/null 2>&1; then
  ok "check --message respects custom commentChar for comments"
else
  fail "check --message respects custom commentChar for comments"
fi
msg="$TMP/r30-msg-b"
printf 'clean subject\n# secretname is content here\n' > "$msg"
if ! "$PL" check --message "$msg" >/dev/null 2>&1; then
  ok "check --message treats # as content under custom commentChar"
else
  fail "check --message treats # as content under custom commentChar"
fi

# 31. E2E: --amend のメッセージも commit-msg hook で block される
cd "$(new_repo r31)"
echo "mode=block" > .privatelintrc && git add .privatelintrc && git commit -qm rc
"$PL" install . >/dev/null
git commit --allow-empty -qm "clean message" >/dev/null 2>&1
if ! git commit --amend --allow-empty -m "amended with secretname" >/dev/null 2>&1; then
  ok "commit-msg hook blocks amend with pattern"
else
  fail "commit-msg hook blocks amend with pattern"
fi

# --- push-dest / --refresh のテスト

# 32. check --push-dest: block mode + パターンヒットURL → 非0
cd "$(new_repo r32)"
echo "mode=block" > .privatelintrc && git add .privatelintrc && git commit -qm rc
if ! "$PL" check --push-dest origin "git@github.com:acme/proj-secretname.git" >/dev/null 2>&1; then
  ok "check --push-dest blocks pattern URL in block mode"
else
  fail "check --push-dest blocks pattern URL in block mode"
fi

# 33. check --push-dest: warn mode で 0 + stderr 警告
cd "$(new_repo r33)"
# rc 無し → デフォルト warn
err="$("$PL" check --push-dest origin "https://example.com/acme/secretname-mirror" 2>&1 >/dev/null)"; rc=$?
if [ $rc -eq 0 ] && echo "$err" | grep -q secretname; then
  ok "check --push-dest warns in warn mode"
else
  fail "check --push-dest warns in warn mode (rc=$rc)"
fi

# 34. check --push-dest: 非ヒットURLは 0 + 出力なし
cd "$(new_repo r34)"
echo "mode=block" > .privatelintrc && git add .privatelintrc && git commit -qm rc
out="$("$PL" check --push-dest origin "git@github.com:acme/public-proj.git" 2>&1)"; rc=$?
if [ $rc -eq 0 ] && [ -z "$out" ]; then
  ok "check --push-dest passes silently on clean URL"
else
  fail "check --push-dest passes silently on clean URL (rc=$rc out=$out)"
fi

# 35. check --push-dest: remote 名側がヒットするケース
cd "$(new_repo r35)"
echo "mode=block" > .privatelintrc && git add .privatelintrc && git commit -qm rc
if ! "$PL" check --push-dest "secretname-mirror" "git@example.com:foo/bar.git" >/dev/null 2>&1; then
  ok "check --push-dest blocks pattern remote name"
else
  fail "check --push-dest blocks pattern remote name"
fi

# 36. E2E: install 済み repo からパターン URL の remote へ push すると block される
cd "$(new_repo r36)"
echo "mode=block" > .privatelintrc && git add .privatelintrc && git commit -qm rc
"$PL" install . >/dev/null
# ローカル bare repo を remote に。remote 名は clean だが URL にパターンを含める。
bare="$TMP/bare-secretname.git"
git init -q --bare "$bare" >/dev/null 2>&1
git remote add origin "$bare"
git commit --allow-empty -qm "safe"
err="$(git push origin HEAD:refs/heads/main 2>&1)"; rc=$?
if [ $rc -ne 0 ] && echo "$err" | grep -q secretname; then
  ok "pre-push hook blocks push to URL with pattern"
else
  fail "pre-push hook blocks push to URL with pattern (rc=$rc err=$err)"
fi

# 37. install --refresh: マーカーブロックは1個、push-dest 呼び出しを含む、マーカー外の既存行は保全
cd "$(new_repo r37)"
# 既存 pre-push (マーカー外) を先に置く
printf '#!/usr/bin/env bash\necho existing-prepush-line\n' > .git/hooks/pre-push
chmod +x .git/hooks/pre-push
# まず旧形式相当の install → その後 refresh
"$PL" install . >/dev/null
# 一旦、既存マーカーブロックの中身を古い内容に書き換え、refresh で最新に置換されることを模す
grep -v "check --push-dest" .git/hooks/pre-push > .git/hooks/pre-push.t && mv .git/hooks/pre-push.t .git/hooks/pre-push
"$PL" install . --refresh >/dev/null
n=$(grep -c ">>> private-lint >>>" .git/hooks/pre-push)
m=$(grep -c "<<< private-lint <<<" .git/hooks/pre-push)
if [ "$n" -eq 1 ] && [ "$m" -eq 1 ] \
   && grep -q "check --push-dest" .git/hooks/pre-push \
   && grep -q "existing-prepush-line" .git/hooks/pre-push; then
  ok "install --refresh replaces marker block, preserves outside lines"
else
  fail "install --refresh replaces marker block, preserves outside lines (markers=$n/$m)"
fi

# 38. install-template --refresh: 同様にマーカーブロックが1個で新内容を含む
GC="$TMP/gc-refresh" TDIR="$TMP/tpl-refresh"
: > "$GC"
mkdir -p "$TDIR/hooks"
printf '#!/bin/sh\necho tpl-existing\n' > "$TDIR/hooks/pre-push"
chmod +x "$TDIR/hooks/pre-push"
GIT_CONFIG_GLOBAL="$GC" "$PL" install-template "$TDIR" >/dev/null 2>&1
# 既存の push-dest 行を潰して refresh を撃つ
grep -v "check --push-dest" "$TDIR/hooks/pre-push" > "$TDIR/hooks/pre-push.t" && mv "$TDIR/hooks/pre-push.t" "$TDIR/hooks/pre-push"
GIT_CONFIG_GLOBAL="$GC" "$PL" install-template "$TDIR" --refresh >/dev/null 2>&1
n=$(grep -c ">>> private-lint >>>" "$TDIR/hooks/pre-push")
if [ "$n" -eq 1 ] \
   && grep -q "check --push-dest" "$TDIR/hooks/pre-push" \
   && grep -q "tpl-existing" "$TDIR/hooks/pre-push"; then
  ok "install-template --refresh replaces marker block, preserves outside lines"
else
  fail "install-template --refresh replaces marker block, preserves outside lines (markers=$n)"
fi

# 39. --refresh: 壊れたマーカー (begin のみ) では fail し、hook を変更しない
cd "$(new_repo r39)"
printf '#!/usr/bin/env bash\n# >>> private-lint >>>\nold body\ntrailing line\n' > .git/hooks/pre-push
chmod +x .git/hooks/pre-push
before="$(cat .git/hooks/pre-push)"
if ! "$PL" install . --refresh >/dev/null 2>&1; then
  after="$(cat .git/hooks/pre-push)"
  if [ "$before" = "$after" ]; then
    ok "refresh fails on broken marker without touching hook"
  else
    fail "refresh fails on broken marker without touching hook (file changed)"
  fi
else
  fail "refresh fails on broken marker without touching hook (exit 0)"
fi

# 40. --refresh: 複数マーカーブロックでは fail し、hook を変更しない
cd "$(new_repo r40)"
{
  printf '#!/usr/bin/env bash\n'
  printf '# >>> private-lint >>>\nblock1\n# <<< private-lint <<<\n'
  printf '# >>> private-lint >>>\nblock2\n# <<< private-lint <<<\n'
} > .git/hooks/pre-commit
chmod +x .git/hooks/pre-commit
before="$(cat .git/hooks/pre-commit)"
if ! "$PL" install . --refresh >/dev/null 2>&1; then
  after="$(cat .git/hooks/pre-commit)"
  [ "$before" = "$after" ] && ok "refresh fails on multiple blocks without touching hook" \
    || fail "refresh fails on multiple blocks without touching hook (file changed)"
else
  fail "refresh fails on multiple blocks without touching hook (exit 0)"
fi

# 41. --refresh: ブロックの位置と後続行の順序を保全する (ブロック後の行がブロック後のまま)
cd "$(new_repo r41)"
"$PL" install . >/dev/null
printf 'post-block-line\n' >> .git/hooks/pre-push
"$PL" install . --refresh >/dev/null 2>&1
last="$(tail -1 .git/hooks/pre-push)"
if [ "$last" = "post-block-line" ] && grep -q "check --push-dest" .git/hooks/pre-push; then
  ok "refresh preserves position of lines after the block"
else
  fail "refresh preserves position of lines after the block (last=$last)"
fi

# 42. check --push-dest: 引数なしは die (非0)
cd "$(new_repo r42)"
if ! "$PL" check --push-dest >/dev/null 2>&1; then
  ok "check --push-dest dies on missing args"
else
  fail "check --push-dest dies on missing args"
fi

# --- check --identity のテスト

# 43. check --identity: 許可リスト内 email は 0
cd "$(new_repo r43)"
# user.email = t@example.com は fixture の許可リストに含まれる
if "$PL" check --identity >/dev/null 2>&1; then
  ok "check --identity passes for allowed email"
else
  fail "check --identity passes for allowed email"
fi

# 44. check --identity: 許可リスト外 email + block → 非0
cd "$(new_repo r44)"
git config user.email off-list@evil.example.com
echo "mode=block" > .privatelintrc
if ! "$PL" check --identity >/dev/null 2>&1; then
  ok "check --identity blocks disallowed email in block mode"
else
  fail "check --identity blocks disallowed email in block mode"
fi

# 45. check --identity: 許可リスト外 email + warn → 0 + stderr 警告
cd "$(new_repo r45)"
git config user.email off-list@evil.example.com
# rc 無し → デフォルト warn
err="$("$PL" check --identity 2>&1 >/dev/null)"; rc=$?
if [ $rc -eq 0 ] && echo "$err" | grep -q "identity"; then
  ok "check --identity warns disallowed email in warn mode"
else
  fail "check --identity warns disallowed email in warn mode (rc=$rc err=$err)"
fi

# 46. check --identity: identities ファイル未作成 → 素通し (0)
cd "$(new_repo r46)"
git config user.email whoever@anywhere.example.com
echo "mode=block" > .privatelintrc
if PRIVATE_LINT_IDENTITIES="$TMP/nonexistent-identities" "$PL" check --identity >/dev/null 2>&1; then
  ok "check --identity passes when identities file is missing"
else
  fail "check --identity passes when identities file is missing"
fi

# 47. check --identity: user.email 未設定 + block → 非0 (メッセージにヒント含む)
cd "$(new_repo r47)"
git config --unset user.email
echo "mode=block" > .privatelintrc
err="$("$PL" check --identity 2>&1)"; rc=$?
if [ $rc -ne 0 ] && echo "$err" | grep -q "git config user.email"; then
  ok "check --identity blocks empty user.email with hint in block mode"
else
  fail "check --identity blocks empty user.email with hint (rc=$rc err=$err)"
fi

# 48. E2E: install 済み repo で許可リスト外 email の git commit が block される
cd "$(new_repo r48)"
echo "mode=block" > .privatelintrc && git add .privatelintrc && git commit -qm rc
"$PL" install . >/dev/null
git config user.email off-list@evil.example.com
# 差分はクリーンで identity 違反だけを起こす
if ! git commit --allow-empty -qm "clean subject" >/dev/null 2>&1; then
  ok "pre-commit hook blocks commit by disallowed identity"
else
  fail "pre-commit hook blocks commit by disallowed identity"
fi

# 49. install-template の pre-commit に --identity 呼び出しが含まれる
GC="$TMP/gc-id-tpl" TDIR="$TMP/tpl-identity"
: > "$GC"
GIT_CONFIG_GLOBAL="$GC" "$PL" install-template "$TDIR" >/dev/null 2>&1
if [ -x "$TDIR/hooks/pre-commit" ] && grep -q -- "check --identity" "$TDIR/hooks/pre-commit"; then
  ok "install-template pre-commit contains check --identity"
else
  fail "install-template pre-commit contains check --identity"
fi

# 50. status 出力に identities 行が含まれる
cd "$(new_repo r50)"
out="$("$PL" status . 2>&1)"
if echo "$out" | grep -q "^identities:"; then
  ok "status shows identities line"
else
  fail "status shows identities line (out=$out)"
fi

# 51. GIT_AUTHOR_EMAIL env での上書きも検査される (user.email は許可内でも env が許可外なら block)
cd "$(new_repo r51)"
echo "mode=block" > .privatelintrc
if ! GIT_AUTHOR_EMAIL="sneaky@evil.example.com" GIT_AUTHOR_NAME=sneaky "$PL" check --identity >/dev/null 2>&1; then
  ok "check --identity catches GIT_AUTHOR_EMAIL override"
else
  fail "check --identity catches GIT_AUTHOR_EMAIL override"
fi

# 52. 既存hookが先頭で exit 0 しても identity 検査は迂回されない (ブロックは先頭挿入)
cd "$(new_repo r52)"
echo "mode=block" > .privatelintrc && git add .privatelintrc && git commit -qm rc
printf '#!/usr/bin/env bash\nexit 0\n' > .git/hooks/pre-commit
chmod +x .git/hooks/pre-commit
"$PL" install . >/dev/null
git config user.email off-list@evil.example.com
if ! git commit --allow-empty -qm "clean subject" >/dev/null 2>&1; then
  ok "identity check not bypassed by early-exit pre-existing hook"
else
  fail "identity check not bypassed by early-exit pre-existing hook"
fi

# 53. identities が空 (コメントのみ) → 素通し + stderr 通知
cd "$(new_repo r53)"
echo "mode=block" > .privatelintrc
empty_ids="$TMP/identities-empty"; printf '# comment only\n\n' > "$empty_ids"
err="$(PRIVATE_LINT_IDENTITIES="$empty_ids" "$PL" check --identity 2>&1)"; rc=$?
if [ $rc -eq 0 ] && echo "$err" | grep -q "有効行が無い"; then
  ok "empty identities file passes through with notice"
else
  fail "empty identities file passes through with notice (rc=$rc err=$err)"
fi

# 54. identities に壊れた ERE があると stderr で通知され、判定は「許可外」に倒れる
cd "$(new_repo r54)"
echo "mode=block" > .privatelintrc
bad_ids="$TMP/identities-bad"; printf '(unclosed\n' > "$bad_ids"
err="$(PRIVATE_LINT_IDENTITIES="$bad_ids" "$PL" check --identity 2>&1)"; rc=$?
if [ $rc -ne 0 ] && echo "$err" | grep -q "不正なERE"; then
  ok "broken ERE in identities reported on stderr"
else
  fail "broken ERE in identities reported on stderr (rc=$rc err=$err)"
fi

# 55. env 未設定 + HOME 隔離 (既定パスに identities 無し) → 素通し
cd "$(new_repo r55)"
echo "mode=block" > .privatelintrc
if env -u PRIVATE_LINT_IDENTITIES -u PRIVATE_LINT_PATTERNS HOME="$TMP/home-iso" "$PL" check --identity >/dev/null 2>&1; then
  ok "default path without identities passes through"
else
  fail "default path without identities passes through"
fi

# --- audit (公開前一括監査) のテスト

# 56. audit: 過去コミットにのみパターンが存在 (HEAD では削除済み) → (history <sha7>) 検出で非0
cd "$(new_repo r56)"
echo "contact secretname here" > a.txt && git add a.txt && git commit -qm add
git rm -q a.txt >/dev/null 2>&1 && git commit -qm rm
out="$("$PL" audit 2>&1)"; rc=$?
if [ $rc -ne 0 ] && echo "$out" | grep -qE '\(history [0-9a-f]{7}\) '; then
  ok "audit detects pattern removed at HEAD via history (with sha7)"
else
  fail "audit detects pattern removed at HEAD via history (rc=$rc out=$out)"
fi

# 57. audit: repo 名 (ディレクトリ名) にパターンを含む → (repo-name) 検出で非0
cd "$(new_repo secretname-proj)"
echo "clean content" > a.txt && git add a.txt && git commit -qm x
out="$("$PL" audit 2>&1)"; rc=$?
if [ $rc -ne 0 ] && echo "$out" | grep -q "(repo-name)"; then
  ok "audit detects pattern in repo name"
else
  fail "audit detects pattern in repo name (rc=$rc out=$out)"
fi

# 58. audit: remote URL にパターン → 非0
cd "$(new_repo r58)"
git remote add origin "git@github.com:acme/secretname-mirror.git"
out="$("$PL" audit 2>&1)"; rc=$?
if [ $rc -ne 0 ] && echo "$out" | grep -q "(remote-url)"; then
  ok "audit detects pattern in remote URL"
else
  fail "audit detects pattern in remote URL (rc=$rc out=$out)"
fi

# 59. audit: クリーンな repo → 0 + サマリ行
cd "$(new_repo r59)"
echo "clean content" > a.txt && git add a.txt && git commit -qm x
out="$("$PL" audit 2>&1)"; rc=$?
if [ $rc -eq 0 ] && echo "$out" | grep -q "検査コミット数"; then
  ok "audit passes clean repo with summary line"
else
  fail "audit passes clean repo with summary line (rc=$rc out=$out)"
fi

# 60. audit: patterns 未作成 → exit 2 + stderr メッセージ
cd "$(new_repo r60)"
err="$(PRIVATE_LINT_PATTERNS="$TMP/nonexistent-audit" "$PL" audit 2>&1 >/dev/null)"; rc=$?
if [ $rc -eq 2 ] && echo "$err" | grep -q "patterns 未設定"; then
  ok "audit exits 2 with stderr notice when patterns missing"
else
  fail "audit exits 2 with stderr notice when patterns missing (rc=$rc err=$err)"
fi

# 61. audit: allow= に一致する行は検出されない
cd "$(new_repo r61)"
printf 'allow=secretname-public\n' > .privatelintrc
echo "this secretname-public is fine" > a.txt && git add a.txt && git commit -qm x
out="$("$PL" audit 2>&1)"; rc=$?
if [ $rc -eq 0 ] && ! echo "$out" | grep -q '\[secretname\]'; then
  ok "audit respects allow= exclusion"
else
  fail "audit respects allow= exclusion (rc=$rc out=$out)"
fi

# 62. audit: patterns がコメントのみ (有効行0) → exit 2
cd "$(new_repo r62)"
empty_pat="$TMP/patterns-empty"; printf '# comment only\n\n' > "$empty_pat"
err="$(PRIVATE_LINT_PATTERNS="$empty_pat" "$PL" audit 2>&1 >/dev/null)"; rc=$?
if [ $rc -eq 2 ] && echo "$err" | grep -q "有効行ゼロ"; then
  ok "audit exits 2 on comment-only patterns"
else
  fail "audit exits 2 on comment-only patterns (rc=$rc err=$err)"
fi

# 63. audit: tracked バイナリファイルがあっても exit code とサマリが壊れない
cd "$(new_repo r63)"
printf 'clean text\n' > a.txt
head -c 256 /dev/urandom > blob.bin
git add a.txt blob.bin && git commit -qm x
out="$("$PL" audit 2>&1)"; rc=$?
if [ $rc -eq 0 ] && echo "$out" | grep -q "検査コミット数"; then
  ok "audit survives tracked binary file"
else
  fail "audit survives tracked binary file (rc=$rc)"
fi

# 64. audit: 未追跡ファイルは対象外 (パターン入り未追跡があっても 0)
cd "$(new_repo r64)"
echo "clean" > a.txt && git add a.txt && git commit -qm x
echo "contact secretname here" > untracked.txt
out="$("$PL" audit 2>&1)"; rc=$?
if [ $rc -eq 0 ]; then
  ok "audit ignores untracked files (documented limitation)"
else
  fail "audit ignores untracked files (rc=$rc out=$out)"
fi

# --- inline-allow (行内 private-lint:allow) のテスト

# 65. inline-allow: 行内に "private-lint:allow" を含む行は block でも除外されて exit 0
cd "$(new_repo r65)"
echo "mode=block" > .privatelintrc
echo "sample secretname line  # private-lint:allow" > a.txt && git add a.txt .privatelintrc
if "$PL" check --staged >/dev/null 2>&1; then
  ok "inline-allow suppresses hit in block mode"
else
  fail "inline-allow suppresses hit in block mode"
fi

# 66. inline-allow: 混在 (allow 行 + 通常ヒット行) → 通常ヒット行だけで非0
cd "$(new_repo r66)"
echo "mode=block" > .privatelintrc
{
  echo "sample secretname first line  # private-lint:allow"
  echo "another secretname bare line"
} > a.txt
git add a.txt .privatelintrc
err="$("$PL" check --staged 2>&1)"; rc=$?
if [ $rc -ne 0 ] \
   && echo "$err" | grep -q "another secretname bare line" \
   && ! echo "$err" | grep -q "sample secretname first line"; then
  ok "inline-allow: only non-allow line is reported"
else
  fail "inline-allow: only non-allow line is reported (rc=$rc err=$err)"
fi

# 67. inline-allow: check --message にも効く
cd "$(new_repo r67)"
echo "mode=block" > .privatelintrc && git add .privatelintrc && git commit -qm rc
msg="$TMP/r67-msg"; echo "note about secretname  # private-lint:allow" > "$msg"
if "$PL" check --message "$msg" >/dev/null 2>&1; then
  ok "inline-allow works in check --message"
else
  fail "inline-allow works in check --message"
fi

# 68. inline-allow: 除外があると stderr に (inline-allow で除外: N行) が出る
cd "$(new_repo r68)"
echo "mode=block" > .privatelintrc
echo "sample secretname line  # private-lint:allow" > a.txt && git add a.txt .privatelintrc
err="$("$PL" check --staged 2>&1)"; rc=$?
if echo "$err" | grep -q "inline-allow で除外: 1行"; then
  ok "inline-allow exclusion count shown on stderr"
else
  fail "inline-allow exclusion count shown on stderr (rc=$rc err=$err)"
fi

# 69. inline-allow: 大文字 PRIVATE-LINT:ALLOW では除外されない (case-sensitive)
cd "$(new_repo r69)"
echo "mode=block" > .privatelintrc
echo "sample secretname line  # PRIVATE-LINT:ALLOW" > a.txt && git add a.txt .privatelintrc
if ! "$PL" check --staged >/dev/null 2>&1; then
  ok "inline-allow is case-sensitive (uppercase not honored)"
else
  fail "inline-allow is case-sensitive (uppercase not honored)"
fi

# 70. inline-allow: push-dest のURLにマーカーを同居させても迂回できない
cd "$(new_repo r70)"
echo "mode=block" > .privatelintrc
if ! "$PL" check --push-dest origin "git@example.com:x/secretname.git#private-lint:allow" >/dev/null 2>&1; then
  ok "inline-allow cannot bypass push-dest metadata line"
else
  fail "inline-allow cannot bypass push-dest metadata line"
fi

# 71. inline-allow: audit の内容行には効く (履歴内の allow 行が除外され rc=0)
cd "$(new_repo r71)"
echo "doc sample secretname  # private-lint:allow" > a.txt && git add a.txt && git commit -qm x
out="$("$PL" audit 2>&1)"; rc=$?
if [ $rc -eq 0 ] && echo "$out" | grep -q "inline-allow で除外"; then
  ok "inline-allow applies to audit content lines"
else
  fail "inline-allow applies to audit content lines (rc=$rc out=$out)"
fi

# 72. inline-allow: check --range にも効く
cd "$(new_repo r72)"
echo "mode=block" > .privatelintrc && git add .privatelintrc && git commit -qm rc
base=$(git rev-parse HEAD)
echo "range sample secretname  # private-lint:allow" > b.txt && git add b.txt && git commit -qm add --no-verify
if "$PL" check --range "$base..HEAD" >/dev/null 2>&1; then
  ok "inline-allow works in check --range"
else
  fail "inline-allow works in check --range"
fi

# 73. inline-allow: 複数除外の件数表示 + 通常ヒットとの併存
cd "$(new_repo r73)"
echo "mode=block" > .privatelintrc
{
  echo "one secretname  # private-lint:allow"
  echo "two secretname  # private-lint:allow"
  echo "three secretname bare"
} > a.txt
git add a.txt .privatelintrc
err="$("$PL" check --staged 2>&1)"; rc=$?
if [ $rc -ne 0 ] && echo "$err" | grep -q "inline-allow で除外: 2行"; then
  ok "inline-allow counts multiple exclusions alongside real hit"
else
  fail "inline-allow counts multiple exclusions alongside real hit (rc=$rc err=$err)"
fi

# --- audit-ignore (baseline 方式の既知検出黙認) のテスト

# 74. audit history 表示に SHA 短縮 7 桁が含まれる (表示形式の明示チェック)
cd "$(new_repo r74)"
echo "contact secretname here" > a.txt && git add a.txt && git commit -qm add
git rm -q a.txt >/dev/null 2>&1 && git commit -qm rm
out="$("$PL" audit 2>&1)"; rc=$?
if [ $rc -ne 0 ] && echo "$out" | grep -qE '\(history [0-9a-f]{7}\) a\.txt:'; then
  ok "audit (history) output includes short sha7"
else
  fail "audit (history) output includes short sha7 (rc=$rc out=$out)"
fi

# 75. audit-ignore: 指紋一致で (history) 検出が消え、rc=0 かつ summary に (baseline で黙認: N件)
cd "$(new_repo r75)"
echo "contact secretname here" > a.txt && git add a.txt && git commit -qm add
sha7="$(git rev-parse HEAD | cut -c1-7)"
git rm -q a.txt >/dev/null 2>&1 && git commit -qm rm
ignore="$TMP/audit-ignore-r75"
printf '%s:a.txt\n' "$sha7" > "$ignore"
out="$(PRIVATE_LINT_AUDIT_IGNORE="$ignore" "$PL" audit 2>&1)"; rc=$?
if [ $rc -eq 0 ] \
   && echo "$out" | grep -q "baseline で黙認: 1件" \
   && ! echo "$out" | grep -q "(history "; then
  ok "audit-ignore suppresses matching history hit and shows count"
else
  fail "audit-ignore suppresses matching history hit (rc=$rc out=$out)"
fi

# 76. audit-ignore: 指紋不一致は引き続き出力され非0 (誤って全部黙認しない)
cd "$(new_repo r76)"
echo "contact secretname here" > a.txt && git add a.txt && git commit -qm add
git rm -q a.txt >/dev/null 2>&1 && git commit -qm rm
ignore="$TMP/audit-ignore-r76"
printf 'deadbee:a.txt\n' > "$ignore"
out="$(PRIVATE_LINT_AUDIT_IGNORE="$ignore" "$PL" audit 2>&1)"; rc=$?
if [ $rc -ne 0 ] \
   && echo "$out" | grep -q "(history " \
   && ! echo "$out" | grep -q "baseline で黙認"; then
  ok "audit-ignore non-matching fingerprint keeps detection"
else
  fail "audit-ignore non-matching fingerprint keeps detection (rc=$rc out=$out)"
fi

# 77. audit-ignore: (worktree) 検出は baseline で黙認できない (HEAD に現存する混入)
cd "$(new_repo r77)"
echo "contact secretname here" > a.txt && git add a.txt && git commit -qm add
sha7="$(git rev-parse HEAD | cut -c1-7)"
ignore="$TMP/audit-ignore-r77"
# (history) 指紋を書いても (worktree) 検出は残るはず
printf '%s:a.txt\n' "$sha7" > "$ignore"
out="$(PRIVATE_LINT_AUDIT_IGNORE="$ignore" "$PL" audit 2>&1)"; rc=$?
if [ $rc -ne 0 ] && echo "$out" | grep -q "(worktree) a\.txt:"; then
  ok "audit-ignore cannot suppress (worktree) detections"
else
  fail "audit-ignore cannot suppress (worktree) detections (rc=$rc out=$out)"
fi

# 78. audit-ignore ファイル未作成 → 従来どおり全件出力、summary に黙認行なし
cd "$(new_repo r78)"
echo "contact secretname here" > a.txt && git add a.txt && git commit -qm add
git rm -q a.txt >/dev/null 2>&1 && git commit -qm rm
out="$(PRIVATE_LINT_AUDIT_IGNORE="$TMP/nonexistent-audit-ignore" "$PL" audit 2>&1)"; rc=$?
if [ $rc -ne 0 ] \
   && echo "$out" | grep -q "(history " \
   && ! echo "$out" | grep -q "baseline で黙認"; then
  ok "missing audit-ignore preserves original behavior"
else
  fail "missing audit-ignore preserves original behavior (rc=$rc out=$out)"
fi

# 79. audit-ignore: コメント行・空行・7桁未満は無視され誤黙認しない
cd "$(new_repo r79)"
echo "contact secretname here" > a.txt && git add a.txt && git commit -qm add
git rm -q a.txt >/dev/null 2>&1 && git commit -qm rm
ignore="$TMP/audit-ignore-r79"
{
  echo "# comment"
  echo ""
  echo "short:a.txt"  # 7桁未満は無視される
} > "$ignore"
out="$(PRIVATE_LINT_AUDIT_IGNORE="$ignore" "$PL" audit 2>&1)"; rc=$?
if [ $rc -ne 0 ] \
   && echo "$out" | grep -q "(history " \
   && ! echo "$out" | grep -q "baseline で黙認"; then
  ok "audit-ignore ignores comments/empty/short-sha entries"
else
  fail "audit-ignore ignores comments/empty/short-sha entries (rc=$rc out=$out)"
fi

# 80. audit-ignore: 8桁以上の指紋も (先頭7桁で照合されて) 黙認できる
cd "$(new_repo r80)"
echo "contact secretname here" > a.txt && git add a.txt && git commit -qm add
sha_long="$(git rev-parse HEAD | cut -c1-12)"  # 12桁指紋を書く
git rm -q a.txt >/dev/null 2>&1 && git commit -qm rm
ignore="$TMP/audit-ignore-r80"
printf '%s:a.txt\n' "$sha_long" > "$ignore"
out="$(PRIVATE_LINT_AUDIT_IGNORE="$ignore" "$PL" audit 2>&1)"; rc=$?
if [ $rc -eq 0 ] && echo "$out" | grep -q "baseline で黙認: 1件"; then
  ok "audit-ignore accepts fingerprints longer than 7 chars"
else
  fail "audit-ignore accepts fingerprints longer than 7 chars (rc=$rc out=$out)"
fi

# 81. audit-ignore: 指紋がSHAの先頭以外に一致しても黙認されない (前方一致限定)
cd "$(new_repo r81)"
echo "contact secretname here" > a.txt && git add a.txt && git commit -qm add
mid7="$(git rev-parse HEAD | cut -c3-9)"   # 先頭でない7桁
git rm -q a.txt >/dev/null 2>&1 && git commit -qm rm
ignore="$TMP/audit-ignore-r81"
printf '%s:a.txt\n' "$mid7" > "$ignore"
out="$(PRIVATE_LINT_AUDIT_IGNORE="$ignore" "$PL" audit 2>&1)"; rc=$?
if [ $rc -ne 0 ] && echo "$out" | grep -q "(history "; then
  ok "audit-ignore requires sha prefix match (mid-sha does not suppress)"
else
  fail "audit-ignore requires sha prefix match (rc=$rc out=$out)"
fi

# 82. audit-ignore: ":12: " を含む嫌らしいファイル名でも正しく黙認できる
cd "$(new_repo r82)"
mkdir -p "we:12: rd" && echo "contact secretname here" > "we:12: rd/a.txt"
git add . && git commit -qm add
sha7="$(git rev-parse HEAD | cut -c1-7)"
git rm -qr "we:12: rd" >/dev/null 2>&1 && git commit -qm rm
ignore="$TMP/audit-ignore-r82"
printf '%s:we:12: rd/a.txt\n' "$sha7" > "$ignore"
out="$(PRIVATE_LINT_AUDIT_IGNORE="$ignore" "$PL" audit 2>&1)"; rc=$?
if [ $rc -eq 0 ] && echo "$out" | grep -q "baseline で黙認: 1件"; then
  ok "audit-ignore handles filenames containing colon-digit patterns"
else
  fail "audit-ignore handles filenames containing colon-digit patterns (rc=$rc out=$out)"
fi

# 83. audit: 末尾改行なしファイルが履歴にあってもコミット境界パースが壊れない
cd "$(new_repo r83)"
printf 'no newline secretname' > a.txt && git add a.txt && git commit -qm add
printf 'second clean file\n' > b.txt && git add b.txt && git commit -qm add2
out="$("$PL" audit 2>&1)"; rc=$?
if [ $rc -ne 0 ] && echo "$out" | grep -qE '\(history [0-9a-f]{7}\) a\.txt:'; then
  ok "audit survives no-trailing-newline files across commit boundaries"
else
  fail "audit survives no-trailing-newline files (rc=$rc out=$out)"
fi

echo "----"
echo "pass=$PASS fail=$FAIL"
[ "$FAIL" -eq 0 ]

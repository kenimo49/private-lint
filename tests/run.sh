#!/usr/bin/env bash
# private-lint のテスト。一時ディレクトリに隔離repo+隔離patternsを作って検証する。
set -uo pipefail

PL="$(cd "$(dirname "$0")/.." && pwd)/private-lint"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

export PRIVATE_LINT_PATTERNS="$TMP/patterns"
cat > "$PRIVATE_LINT_PATTERNS" << 'EOF'
# テスト用パターン
secretname
taro@example\.co\.jp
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

echo "----"
echo "pass=$PASS fail=$FAIL"
[ "$FAIL" -eq 0 ]

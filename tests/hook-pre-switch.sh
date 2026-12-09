#!/usr/bin/env bash
# Проверка HOOK_PRE_SWITCH без сервера: хук не задан, успешен, упал.
# Дополнительно: пустое значение и DRY_RUN (хук не выполняется).
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
DK=$ROOT/bin/dk-deploy
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

FAKE=$TMP/bin
mkdir -p "$FAKE"
cat > "$FAKE/curl" <<'EOF'
#!/bin/sh
echo 200
EOF
chmod +x "$FAKE/curl"

SRC=$TMP/src
mkdir -p "$SRC"
git -C "$SRC" init -q -b main
git -C "$SRC" config user.email test@example.com
git -C "$SRC" config user.name test
echo '<html>ok</html>' > "$SRC/index.html"
git -C "$SRC" add index.html
git -C "$SRC" commit -q -m init

fail(){ printf 'FAIL: %s\n' "$*" >&2; exit 1; }
ok(){ printf 'OK: %s\n' "$*"; }

run_deploy(){
  local conf=$1
  shift
  set +e
  OUT=$(PATH="$FAKE:$PATH" env "$@" "$DK" "$SRC" "$conf" 2>&1)
  ST=$?
  set -e
}

new_app(){
  APP=$TMP/apps/$1
  mkdir -p "$APP/releases/20200101-000000-old" "$APP/shared"
  echo secret > "$APP/shared/.env"
  ln -s "$APP/releases/20200101-000000-old" "$APP/current"
  OLD=$APP/releases/20200101-000000-old
}

conf_header(){
  cat <<EOF
DOMAIN=example.test
APP_DIR=$APP
HEALTH_PATH=/
HEALTH_SCHEME=http
PHP_LINT=off
KEEP_RELEASES=5
SHARED_FILES=".env"
EOF
}

release_path(){
  printf '%s\n' "$OUT" | sed -n 's/.*Релиз //p' | head -n 1
}

assert_current(){
  local got
  got=$(readlink "$APP/current")
  [ "$got" = "$1" ] || fail "current=$got, ожидалось $1"
}

# 1. Хук не задан: в логе нет pre_switch, current переключён.
new_app unset
CONF=$TMP/unset.conf
conf_header > "$CONF"
run_deploy "$CONF"
[ "$ST" -eq 0 ] || fail "хук не задан: код $ST
$OUT"
printf '%s\n' "$OUT" | grep -q 'pre_switch' && fail "хук не задан: в логе есть pre_switch
$OUT"
REL=$(release_path)
if [ -z "$REL" ] || [ ! -d "$REL" ]; then
  fail "хук не задан: релиз не найден
$OUT"
fi
assert_current "$REL"
[ -L "$REL/.env" ] || fail "хук не задан: нет симлинка shared/.env"
ok "хук не задан: current переключён"

# 1b. Пустая строка — то же самое.
new_app empty
CONF=$TMP/empty.conf
{ conf_header; echo 'HOOK_PRE_SWITCH=""'; } > "$CONF"
run_deploy "$CONF"
[ "$ST" -eq 0 ] || fail "пустой хук: код $ST
$OUT"
printf '%s\n' "$OUT" | grep -q 'pre_switch' && fail "пустой хук: в логе есть pre_switch
$OUT"
REL=$(release_path)
assert_current "$REL"
ok "пустой хук: поведение как без хука"

# 2. Хук успешен: cwd = релиз, симлинк уже есть, current переключён.
new_app ok
ORDER=$TMP/order-ok
CONF=$TMP/ok.conf
{
  conf_header
  cat <<EOF
HOOK_BUILD='echo build >> $ORDER'
HOOK_PRE_SWITCH='test -L .env && printf %s "\$PWD" > pre-switch-ok && echo pre >> $ORDER'
HOOK_AFTER_SWITCH='echo after >> $ORDER'
EOF
} > "$CONF"
run_deploy "$CONF"
[ "$ST" -eq 0 ] || fail "успех: код $ST
$OUT"
printf '%s\n' "$OUT" | grep -q 'pre_switch: test -L .env' || fail "нет лога начала хука
$OUT"
printf '%s\n' "$OUT" | grep -q 'pre_switch завершён, код 0' || fail "нет лога конца хука
$OUT"
REL=$(release_path)
assert_current "$REL"
[ -f "$REL/pre-switch-ok" ] || fail "хук не записал маркер в релиз"
[ "$(cat "$REL/pre-switch-ok")" = "$REL" ] || fail "cwd хука: $(cat "$REL/pre-switch-ok"), релиз: $REL"
[ "$(cat "$ORDER")" = $'build\npre\nafter' ] || fail "порядок хуков: $(cat "$ORDER")"
ok "хук успешен: current переключён, cwd=релиз"

# 3. Хук упал: current на старом релизе, новый удалён, after_switch не запускался.
new_app bad
ORDER=$TMP/order-bad
CONF=$TMP/bad.conf
{
  conf_header
  cat <<EOF
HOOK_BUILD='echo build >> $ORDER'
HOOK_PRE_SWITCH='echo pre >> $ORDER; exit 3'
HOOK_AFTER_SWITCH='echo after >> $ORDER'
EOF
} > "$CONF"
run_deploy "$CONF"
[ "$ST" -ne 0 ] || fail "падение хука: deploy завершился нулём
$OUT"
printf '%s\n' "$OUT" | grep -q 'pre_switch завершён, код 3' || fail "нет кода выхода
$OUT"
printf '%s\n' "$OUT" | grep -q 'ОШИБКА: хук pre_switch завершился с кодом 3' || fail "нет die
$OUT"
printf '%s\n' "$OUT" | grep -q 'Выкладка остановлена, текущий сайт не тронут' || fail "нет сообщения trap
$OUT"
if printf '%s\n' "$OUT" | grep -q 'current ->'; then fail "current переключался
$OUT"; fi
if printf '%s\n' "$OUT" | grep -q 'АВТООТКАТ'; then fail "сработал автооткат
$OUT"; fi
assert_current "$OLD"
REL=$(release_path)
[ -n "$REL" ] || fail "нет пути релиза в логе
$OUT"
[ ! -d "$REL" ] || fail "релиз не удалён: $REL"
[ -d "$OLD" ] || fail "старый релиз пропал"
[ "$(cat "$ORDER")" = $'build\npre' ] || fail "после падения не должно быть after_switch: $(cat "$ORDER")"
ok "хук упал: current не переключён, релиз удалён"

# DRY_RUN: хук с exit 9 не выполняется, в логе есть пометка.
new_app dry
ORDER=$TMP/order-dry
: > "$ORDER"
CONF=$TMP/dry.conf
{
  conf_header
  cat <<EOF
HOOK_PRE_SWITCH='echo ran >> $ORDER; exit 9'
EOF
} > "$CONF"
run_deploy "$CONF" DRY_RUN=1
[ "$ST" -eq 0 ] || fail "DRY_RUN: код $ST
$OUT"
printf '%s\n' "$OUT" | grep -q 'DRY_RUN: pre_switch был бы запущен' || fail "нет пометки DRY_RUN
$OUT"
printf '%s\n' "$OUT" | grep -q 'переключение пропущено' || fail "нет обычного сообщения DRY_RUN
$OUT"
if printf '%s\n' "$OUT" | grep -q 'pre_switch завершён'; then fail "DRY_RUN выполнил хук
$OUT"; fi
[ ! -s "$ORDER" ] || fail "DRY_RUN записал след хука: $(cat "$ORDER")"
assert_current "$OLD"
REL=$(release_path)
[ ! -d "$REL" ] || fail "DRY_RUN не удалил собранный релиз"
ok "DRY_RUN: хук не выполнен, в логе есть пометка"

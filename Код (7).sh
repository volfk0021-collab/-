#!/usr/bin/env bash
# =============================================================================
# tests/run_tests.sh — автоматическая проверка скриптов на тестовых данных.
# Все данные создаются во временном каталоге и удаляются после завершения.
# Запуск: ./tests/run_tests.sh
# =============================================================================
set -uo pipefail

BASE_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
T="$(mktemp -d)"
HTTP_PID=""
cleanup_test() {
  if [[ -n "$HTTP_PID" ]]; then kill "$HTTP_PID" 2>/dev/null; fi
  rm -rf -- "$T"
}
trap cleanup_test EXIT

PASS=0; FAIL=0
ok()   { echo "  [PASS] $1"; PASS=$((PASS + 1)); }
fail() { echo "  [FAIL] $1"; FAIL=$((FAIL + 1)); }
assert_rc() {
  local expected="$1" actual="$2" name="$3"
  if [[ "$actual" -eq "$expected" ]]; then ok "$name"; else fail "$name (ожидался код $expected, получен $actual)"; fi
}
assert_true() {
  local name="$1"; shift
  if "$@"; then ok "$name"; else fail "$name"; fi
}

# Отдельная конфигурация, чтобы тесты не трогали системные каталоги
CONF="$T/test.conf"
cat > "$CONF" <<EOF
LOG_DIR="$T/logs"
STATE_DIR="$T/state"
NOTIFY_EMAIL=""
EOF

# Запуск скрипта с тестовым конфигом; печатает код возврата
run() { "$@" -c "$CONF" -q > "$T/out.txt" 2>&1; echo $?; }

# ---------------------------------------------------------------- backup.sh
echo "== backup.sh =="
mkdir -p "$T/src/sub"
echo "a" > "$T/src/a.txt"
echo "b" > "$T/src/sub/b.txt"

rc=$(run "$BASE_DIR/backup.sh" -s "$T/src" -d "$T/bk" -t full -n test)
assert_rc 0 "$rc" "полная копия выполняется без ошибок"
full="$(ls "$T/bk"/test_full_*.tar.gz 2>/dev/null | head -n1)"
assert_true "архив полной копии создан" test -f "$full"
assert_true "полная копия содержит a.txt" bash -c "tar -tzf '$full' | grep -q 'src/a.txt'"
assert_true "контрольная сумма корректна" bash -c "cd '$T/bk' && sha256sum -c --quiet \"\$(basename '$full').sha256\""

sleep 1
echo "c" > "$T/src/c.txt"
rc=$(run "$BASE_DIR/backup.sh" -s "$T/src" -d "$T/bk" -t incremental -n test)
assert_rc 0 "$rc" "инкрементальная копия выполняется без ошибок"
inc="$(ls "$T/bk"/test_incremental_*.tar.gz 2>/dev/null | head -n1)"
assert_true "инкрементальная копия содержит новый файл" bash -c "tar -tzf '$inc' | grep -q 'src/c.txt'"
assert_true "инкрементальная копия не содержит неизменённый файл" bash -c "! tar -tzf '$inc' | grep -q 'src/a.txt'"

mkdir -p "$T/restore"
tar -xzf "$full" -C "$T/restore" --listed-incremental=/dev/null
tar -xzf "$inc"  -C "$T/restore" --listed-incremental=/dev/null
assert_true "восстановление full + incremental" test -f "$T/restore$T/src/c.txt"

before=$(ls "$T/bk"/*.tar.gz | wc -l)
rc=$(run "$BASE_DIR/backup.sh" -s "$T/src" -d "$T/bk" -t full -n test -D)
after=$(ls "$T/bk"/*.tar.gz | wc -l)
assert_rc 0 "$rc" "dry-run завершается успешно"
assert_true "dry-run не создаёт архив" test "$before" -eq "$after"

rc=$(run "$BASE_DIR/backup.sh" -s "$T/nope" -d "$T/bk")
assert_rc 2 "$rc" "ошибка при несуществующем источнике"
rc=$(run "$BASE_DIR/backup.sh" -s "$T/src" -d "$T/bk" -t weekly)
assert_rc 2 "$rc" "ошибка при неверном типе копирования"
rc=$(run "$BASE_DIR/backup.sh" -s "$T/src")
assert_rc 2 "$rc" "ошибка без каталога назначения"

# ---------------------------------------------------------- log_analyzer.sh
echo "== log_analyzer.sh =="
cat > "$T/app.log" <<'EOF'
2026-12-01 10:00:01 INFO Service started
2026-12-01 10:00:02 WARNING Disk usage 85%
2026-12-01 10:00:03 ERROR Connection to db failed
2026-12-01 10:00:04 ERROR Connection to db failed
2026-12-01 10:00:05 WARN Slow query 1200ms
2026-12-01 10:00:06 CRITICAL Out of memory
2026-12-01 10:00:07 INFO Request ok
EOF

rc=$(run "$BASE_DIR/log_analyzer.sh" -f "$T/app.log" -o "$T/reports" -T 0)
assert_rc 0 "$rc" "анализ лога без порога"
assert_true "подсчитано 3 ошибки" grep -qE '^Ошибок: +3$' "$T/out.txt"
assert_true "подсчитано 2 предупреждения" grep -qE '^Предупреждений: +2$' "$T/out.txt"
assert_true "отчёт сохранён в файл" bash -c "ls '$T/reports'/report_app.log_*.txt >/dev/null 2>&1"

rc=$(run "$BASE_DIR/log_analyzer.sh" -f "$T/app.log" -o "$T/reports" -T 3 -n)
assert_rc 10 "$rc" "код 10 при превышении порога"

rc=$(run "$BASE_DIR/log_analyzer.sh" -f "$T/missing.log" -o "$T/reports")
assert_rc 2 "$rc" "ошибка при отсутствии лог-файла"
rc=$(run "$BASE_DIR/log_analyzer.sh" -f "$T/app.log" -o "$T/reports" -e '(')
assert_rc 2 "$rc" "ошибка при некорректном регулярном выражении"

run "$BASE_DIR/log_analyzer.sh" -f "$T/app.log" -o "$T/reports" -T 0 -i >/dev/null
run "$BASE_DIR/log_analyzer.sh" -f "$T/app.log" -o "$T/reports" -T 0 -i >/dev/null
assert_true "режим -i: без новых строк 0 ошибок" grep -qE '^Ошибок: +0$' "$T/out.txt"
echo "2026-12-01 10:00:08 ERROR Disk failure" >> "$T/app.log"
run "$BASE_DIR/log_analyzer.sh" -f "$T/app.log" -o "$T/reports" -T 0 -i >/dev/null
assert_true "режим -i: учтена только новая ошибка" grep -qE '^Ошибок: +1$' "$T/out.txt"

# --------------------------------------------------------- service_check.sh
echo "== service_check.sh =="
rc=$(run "$BASE_DIR/service_check.sh" -t 127.0.0.1:1 -T 1 -a 1 -n)
assert_rc 10 "$rc" "закрытый порт определяется как DOWN"
assert_true "состояние DOWN сохранено" grep -rqx DOWN "$T/state"

rc=$(run "$BASE_DIR/service_check.sh" -t "bad target" -n)
assert_rc 2 "$rc" "ошибка при некорректной цели"
rc=$(run "$BASE_DIR/service_check.sh" -t 127.0.0.1:70000 -n)
assert_rc 2 "$rc" "ошибка при порте вне диапазона"

if command -v python3 >/dev/null 2>&1; then
  python3 -m http.server 18080 --bind 127.0.0.1 --directory "$T" >/dev/null 2>&1 &
  HTTP_PID=$!
  sleep 1
  rc=$(run "$BASE_DIR/service_check.sh" -t 127.0.0.1:18080 -T 2 -a 2 -n)
  assert_rc 0 "$rc" "открытый TCP-порт определяется как UP"
  if command -v curl >/dev/null 2>&1; then
    rc=$(run "$BASE_DIR/service_check.sh" -t http://127.0.0.1:18080/ -T 2 -a 2 -n)
    assert_rc 0 "$rc" "HTTP-сервис отвечает 2xx"
  else
    echo "  [SKIP] curl не установлен — HTTP-проверка пропущена"
  fi
else
  echo "  [SKIP] python3 не установлен — проверка открытого порта пропущена"
fi

# --------------------------------------------------------------- cleanup.sh
echo "== cleanup.sh =="
mkdir -p "$T/tmpdata/old_dir"
touch -d '10 days ago' "$T/tmpdata/old.tmp" "$T/tmpdata/old.log" "$T/tmpdata/old_dir"
touch "$T/tmpdata/new.tmp"

rc=$(run "$BASE_DIR/cleanup.sh" -p "$T/tmpdata" -a 7 -n)
assert_rc 0 "$rc" "dry-run завершается успешно"
assert_true "dry-run ничего не удаляет" test -f "$T/tmpdata/old.tmp"
assert_true "dry-run логирует кандидатов" grep -q 'DRY-RUN' "$T/logs/cleanup.log"

rc=$(run "$BASE_DIR/cleanup.sh" -p "$T/tmpdata" -a 7 -m '*.tmp')
assert_rc 0 "$rc" "очистка по маске"
assert_true "старый .tmp удалён" test ! -e "$T/tmpdata/old.tmp"
assert_true "старый .log не тронут маской" test -f "$T/tmpdata/old.log"
assert_true "новый файл сохранён" test -f "$T/tmpdata/new.tmp"
assert_true "пустой устаревший каталог удалён" test ! -e "$T/tmpdata/old_dir"

rc=$(run "$BASE_DIR/cleanup.sh" -p "$T/tmpdata" -a 7)
assert_true "старый .log удалён без маски" test ! -e "$T/tmpdata/old.log"

rc=$(run "$BASE_DIR/cleanup.sh" -p / -a 7 -n)
assert_rc 2 "$rc" "отказ очищать корневой каталог"
rc=$(run "$BASE_DIR/cleanup.sh" -p "$T/nope" -a 7)
assert_rc 2 "$rc" "ошибка при отсутствии каталогов"
rc=$(run "$BASE_DIR/cleanup.sh" -p "$T/tmpdata" -a abc)
assert_rc 2 "$rc" "ошибка при нечисловом возрасте"

# ------------------------------------------------------------------- Итог
echo
echo "Пройдено: $PASS, провалено: $FAIL"
(( FAIL == 0 ))
#!/usr/bin/env bash
# =============================================================================
# service_check.sh — проверка доступности сервисов.
#
# Цели: host:port (TCP-проверка через /dev/tcp) или http(s)://URL
# (HTTP-проверка через curl, успех — коды 2xx/3xx).
# Каждая цель проверяется до ATTEMPTS раз. Результаты пишутся в лог.
# Уведомление отправляется при смене состояния: UP -> DOWN (сбой)
# и DOWN -> UP (восстановление), чтобы не дублировать сообщения при
# каждом запуске из cron.
# =============================================================================
set -Eeuo pipefail

BASE_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$BASE_DIR/lib/common.sh"

usage() {
  cat <<EOF
Использование: $(basename "$0") [параметры]

  -t TARGET  Цель: host:port или http(s)://URL. Можно указывать несколько раз.
  -f FILE    Файл со списком целей (по одной в строке, # — комментарий).
  -T SEC     Таймаут одной проверки в секундах (по умолчанию 5).
  -a NUM     Число попыток (по умолчанию 3).
  -n         Не отправлять уведомления.
  -c FILE    Файл конфигурации (список SERVICES).
  -q         Тихий режим: выводить только недоступные сервисы и ошибки.
  -h         Справка.

Примеры:
  $(basename "$0") -t 127.0.0.1:22 -t https://example.com
  $(basename "$0") -f /etc/sysadmin-tools/services.txt -T 3 -a 2

Коды возврата: 0 — все сервисы доступны, 2 — неверные параметры,
               3 — нет утилиты, 10 — есть недоступные сервисы.
EOF
}

CLI_TARGETS=(); CLI_FILE=""; CLI_TIMEOUT=""; CLI_ATTEMPTS=""; CLI_CONFIG=""
NO_NOTIFY=0; QUIET=0

while getopts ":t:f:T:a:c:nqh" opt; do
  case "$opt" in
    t) CLI_TARGETS+=("$OPTARG") ;;
    f) CLI_FILE="$OPTARG" ;;
    T) CLI_TIMEOUT="$OPTARG" ;;
    a) CLI_ATTEMPTS="$OPTARG" ;;
    c) CLI_CONFIG="$OPTARG" ;;
    n) NO_NOTIFY=1 ;;
    q) QUIET=1 ;;
    h) usage; exit 0 ;;
    :) usage >&2; die "Параметр -$OPTARG требует значение" "$E_USAGE" ;;
    \?) usage >&2; die "Неизвестный параметр: -$OPTARG" "$E_USAGE" ;;
  esac
done
shift $((OPTIND - 1))
(( $# == 0 )) || die "Лишние аргументы: $*" "$E_USAGE"

load_config "$CLI_CONFIG"
init_env
setup_traps

TIMEOUT="${CLI_TIMEOUT:-${CHECK_TIMEOUT:-5}}"
ATTEMPTS="${CLI_ATTEMPTS:-${CHECK_ATTEMPTS:-3}}"
is_uint "$TIMEOUT" && (( TIMEOUT > 0 )) || die "Таймаут должен быть целым числом > 0: '$TIMEOUT'" "$E_USAGE"
is_uint "$ATTEMPTS" && (( ATTEMPTS > 0 )) || die "Число попыток должно быть целым числом > 0: '$ATTEMPTS'" "$E_USAGE"

# ---- Сбор списка целей ------------------------------------------------------
TARGETS=("${CLI_TARGETS[@]+"${CLI_TARGETS[@]}"}")

if [[ -n "$CLI_FILE" ]]; then
  [[ -e "$CLI_FILE" ]] || die "Файл со списком целей не найден: $CLI_FILE" "$E_USAGE"
  [[ -r "$CLI_FILE" ]] || die "Нет прав на чтение: $CLI_FILE" "$E_PERM"
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%%#*}"
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    if [[ -n "$line" ]]; then TARGETS+=("$line"); fi
  done < "$CLI_FILE"
fi

if (( ${#TARGETS[@]} == 0 )); then
  TARGETS=("${SERVICES[@]+"${SERVICES[@]}"}")
fi
(( ${#TARGETS[@]} > 0 )) || die "Не задано ни одной цели (-t, -f или SERVICES в конфиге)" "$E_USAGE"

# ---- Валидация целей --------------------------------------------------------
NEED_CURL=0
for spec in "${TARGETS[@]}"; do
  if [[ "$spec" =~ ^https?://[^[:space:]]+$ ]]; then
    NEED_CURL=1
  elif [[ "$spec" =~ ^([A-Za-z0-9._-]+):([0-9]{1,5})$ ]] \
       && (( 10#${BASH_REMATCH[2]} >= 1 && 10#${BASH_REMATCH[2]} <= 65535 )); then
    :
  else
    die "Некорректная цель: '$spec' (ожидается host:port или http(s)://URL)" "$E_USAGE"
  fi
done

require_cmd timeout sha1sum
if (( NEED_CURL )); then require_cmd curl; fi

acquire_lock

# ---- Функции проверки -------------------------------------------------------
LAST_DETAIL=""

check_tcp() {
  local host="$1" port="$2"
  LAST_DETAIL="TCP $host:$port"
  # Аргументы передаются позиционно — без подстановки в текст команды
  timeout "$TIMEOUT" bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$host" "$port" >/dev/null 2>&1
}

check_http() {
  local url="$1" code
  code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time "$TIMEOUT" -L "$url" 2>/dev/null)" || code="000"
  LAST_DETAIL="HTTP $code"
  [[ "$code" =~ ^[23][0-9][0-9]$ ]]
}

check_once() {
  local spec="$1"
  if [[ "$spec" =~ ^https?:// ]]; then
    check_http "$spec"
  else
    check_tcp "${spec%:*}" "${spec##*:}"
  fi
}

state_file_for() {
  printf '%s/svc_%s.state' "$STATE_DIR" "$(printf '%s' "$1" | sha1sum | cut -c1-16)"
}

# ---- Основной цикл ----------------------------------------------------------
DOWN=(); NEW_DOWN=(); RECOVERED=(); UP_COUNT=0

for spec in "${TARGETS[@]}"; do
  ok=0
  start_ns="$(date +%s%N)"
  for (( i = 1; i <= ATTEMPTS; i++ )); do
    if check_once "$spec"; then ok=1; break; fi
    if (( i < ATTEMPTS )); then sleep 1; fi
  done
  elapsed_ms=$(( ( $(date +%s%N) - start_ns ) / 1000000 ))

  sf="$(state_file_for "$spec")"
  prev="UNKNOWN"
  if [[ -f "$sf" ]]; then prev="$(<"$sf")"; fi

  if (( ok )); then
    UP_COUNT=$((UP_COUNT + 1))
    log_info "UP    $spec ($LAST_DETAIL, ${elapsed_ms} мс)"
    echo "UP" > "$sf"
    if [[ "$prev" == "DOWN" ]]; then RECOVERED+=("$spec"); fi
  else
    DOWN+=("$spec")
    log_error "DOWN  $spec ($LAST_DETAIL, попыток: $ATTEMPTS, ${elapsed_ms} мс)"
    echo "DOWN" > "$sf"
    if [[ "$prev" != "DOWN" ]]; then NEW_DOWN+=("$spec"); fi
  fi
done

log_info "Итог: доступно $UP_COUNT из ${#TARGETS[@]}, недоступно ${#DOWN[@]}"

# ---- Уведомления ------------------------------------------------------------
if (( NO_NOTIFY == 0 )); then
  if (( ${#NEW_DOWN[@]} > 0 )); then
    notify "[service_check] $(hostname): недоступно сервисов — ${#NEW_DOWN[@]}" \
           "$(printf 'Недоступны:\n'; printf '  %s\n' "${NEW_DOWN[@]}")"
  fi
  if (( ${#RECOVERED[@]} > 0 )); then
    notify "[service_check] $(hostname): восстановлено сервисов — ${#RECOVERED[@]}" \
           "$(printf 'Снова доступны:\n'; printf '  %s\n' "${RECOVERED[@]}")"
  fi
fi

if (( ${#DOWN[@]} > 0 )); then exit "$E_ALERT"; fi
exit "$E_OK"
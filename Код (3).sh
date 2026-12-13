#!/usr/bin/env bash
# =============================================================================
# log_analyzer.sh — анализ лог-файла.
#
# Подсчитывает строки с ошибками и предупреждениями (по регулярным
# выражениям), формирует отчёт с самыми частыми сообщениями, сохраняет
# его в файл и выводит в stdout. При превышении порога ошибок отправляет
# уведомление и завершается с кодом 10.
# Режим -i анализирует только строки, добавленные с прошлого запуска
# (с учётом ротации лога), что удобно для cron.
# =============================================================================
set -Eeuo pipefail

BASE_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$BASE_DIR/lib/common.sh"

DEFAULT_ERR_RE='\b(error|fatal|fail(ed|ure)?|crit(ical)?|emerg|alert)\b'
DEFAULT_WARN_RE='\b(warn(ing)?)\b'

usage() {
  cat <<EOF
Использование: $(basename "$0") -f LOGFILE [параметры]

  -f FILE    Анализируемый лог-файл (поддерживается .gz).
  -o DIR     Каталог для отчётов.
  -e REGEX   Регулярное выражение для ошибок (grep -E, без учёта регистра).
  -w REGEX   Регулярное выражение для предупреждений.
  -T NUM     Порог ошибок для уведомления (0 — не уведомлять). По умолчанию 10.
  -N NUM     Количество самых частых сообщений в отчёте. По умолчанию 10.
  -i         Инкрементальный режим: анализировать только новые строки.
  -n         Не отправлять уведомления.
  -c FILE    Файл конфигурации.
  -q         Тихий режим (отчёт всё равно выводится в stdout).
  -h         Справка.

Примеры:
  $(basename "$0") -f /var/log/syslog
  $(basename "$0") -f /var/log/nginx/error.log -T 50 -i
  $(basename "$0") -f app.log -e 'exception|error' -w 'deprecated|warn'

Коды возврата: 0 — успех, 2 — неверные параметры / нет файла,
               4 — нет прав, 10 — превышен порог ошибок.
EOF
}

CLI_FILE=""; CLI_REPORT_DIR=""; CLI_ERR_RE=""; CLI_WARN_RE=""
CLI_THRESHOLD=""; CLI_TOP=""; CLI_CONFIG=""
INCREMENTAL=0; NO_NOTIFY=0; QUIET=0

while getopts ":f:o:e:w:T:N:c:inqh" opt; do
  case "$opt" in
    f) CLI_FILE="$OPTARG" ;;
    o) CLI_REPORT_DIR="$OPTARG" ;;
    e) CLI_ERR_RE="$OPTARG" ;;
    w) CLI_WARN_RE="$OPTARG" ;;
    T) CLI_THRESHOLD="$OPTARG" ;;
    N) CLI_TOP="$OPTARG" ;;
    c) CLI_CONFIG="$OPTARG" ;;
    i) INCREMENTAL=1 ;;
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

LOG="${CLI_FILE:-${LOG_ANALYZE_FILE:-}}"
REPORT_DIR="${CLI_REPORT_DIR:-${REPORT_DIR:-$BASE_DIR/reports}}"
ERR_RE="${CLI_ERR_RE:-${ERROR_PATTERN:-$DEFAULT_ERR_RE}}"
WARN_RE="${CLI_WARN_RE:-${WARN_PATTERN:-$DEFAULT_WARN_RE}}"
THRESHOLD="${CLI_THRESHOLD:-${ERROR_THRESHOLD:-10}}"
TOP="${CLI_TOP:-${TOP_COUNT:-10}}"

# ---- Проверка входных данных ------------------------------------------------
[[ -n "$LOG" ]] || die "Не указан лог-файл (-f или LOG_ANALYZE_FILE)" "$E_USAGE"
[[ -e "$LOG" ]] || die "Лог-файл не найден: $LOG" "$E_USAGE"
[[ -f "$LOG" ]] || die "Не является обычным файлом: $LOG" "$E_USAGE"
[[ -r "$LOG" ]] || die "Нет прав на чтение: $LOG (запустите через sudo или добавьте пользователя в группу adm)" "$E_PERM"
is_uint "$THRESHOLD" || die "Порог должен быть целым числом >= 0: '$THRESHOLD'" "$E_USAGE"
is_uint "$TOP" && (( TOP > 0 )) || die "Значение -N должно быть целым числом > 0: '$TOP'" "$E_USAGE"

check_regex() {
  local rc=0
  grep -qE -- "$1" <<< "" || rc=$?
  if (( rc == 2 )); then
    die "Некорректное регулярное выражение: $1" "$E_USAGE"
  fi
}
check_regex "$ERR_RE"
check_regex "$WARN_RE"

require_cmd grep sed sort uniq head wc stat

mkdir -p -- "$REPORT_DIR" 2>/dev/null || die "Не удалось создать каталог отчётов: $REPORT_DIR" "$E_PERM"
[[ -w "$REPORT_DIR" ]] || die "Нет прав на запись в каталог отчётов: $REPORT_DIR" "$E_PERM"

TMP="$(mktemp)"
trap 'rm -f -- "$TMP"' EXIT

# ---- Подготовка данных для анализа -----------------------------------------
SRC="$LOG"
MODE="весь файл"
STATE_FILE=""
NEW_STATE=""

if [[ "$LOG" == *.gz ]]; then
  (( INCREMENTAL == 0 )) || die "Режим -i не поддерживается для сжатых файлов" "$E_USAGE"
  require_cmd zcat
  zcat -- "$LOG" > "$TMP" || die "Не удалось распаковать: $LOG" "$E_GENERAL"
  SRC="$TMP"
elif (( INCREMENTAL )); then
  require_cmd sha1sum tail
  STATE_FILE="$STATE_DIR/logpos_$(printf '%s' "$(readlink -f -- "$LOG")" | sha1sum | cut -c1-16)"
  inode="$(stat -c %i -- "$LOG")"
  size="$(stat -c %s -- "$LOG")"
  offset=0
  if [[ -f "$STATE_FILE" ]]; then
    old_inode=""; old_offset=""
    read -r old_inode old_offset < "$STATE_FILE" || true
    if [[ "$old_inode" == "$inode" ]] && is_uint "$old_offset" && (( old_offset <= size )); then
      offset="$old_offset"
    else
      log_info "Обнаружена ротация лога — анализ с начала файла"
    fi
  fi
  tail -c +"$((offset + 1))" -- "$LOG" | head -c "$((size - offset))" > "$TMP" || true
  SRC="$TMP"
  MODE="только новые данные (с позиции $offset байт)"
  NEW_STATE="$inode $size"
fi

# ---- Подсчёт ----------------------------------------------------------------
# Нормализация сообщений: убираем метки времени, PID и числа,
# чтобы одинаковые по смыслу строки группировались вместе.
normalize() {
  sed -E \
    -e 's/^[A-Z][a-z]{2} +[0-9]{1,2} [0-9:]{8} //' \
    -e 's/^[0-9]{4}-[0-9]{2}-[0-9]{2}[T ][0-9:.,]+(Z|[+-][0-9:]+)? ?//' \
    -e 's/\[[0-9]+\]//g' \
    -e 's/0x[0-9a-fA-F]+/0xN/g' \
    -e 's/[0-9]+/N/g'
}

TOTAL="$(wc -l < "$SRC")"
ERRORS="$(grep -ciE -- "$ERR_RE" "$SRC" || true)"
WARNINGS="$( { grep -iE -- "$WARN_RE" "$SRC" || true; } | { grep -viE -- "$ERR_RE" || true; } | wc -l)"

TOP_ERRORS="$( { grep -iE -- "$ERR_RE" "$SRC" || true; } | normalize | sort | uniq -c | sort -rn | head -n "$TOP" || true)"
TOP_WARNINGS="$( { grep -iE -- "$WARN_RE" "$SRC" || true; } | { grep -viE -- "$ERR_RE" || true; } \
                 | normalize | sort | uniq -c | sort -rn | head -n "$TOP" || true)"

# ---- Отчёт ------------------------------------------------------------------
REPORT="$REPORT_DIR/report_$(basename "$LOG")_$(date '+%Y%m%d_%H%M%S')_$$.txt"
{
  echo "==================== ОТЧЁТ АНАЛИЗА ЛОГА ===================="
  echo "Файл: $LOG"
  echo "Хост: $(hostname)"
  echo "Дата отчёта: $(date '+%F %T')"
  echo "Режим: $MODE"
  echo "------------------------------------------------------------"
  echo "Всего строк:     $TOTAL"
  echo "Ошибок:          $ERRORS"
  echo "Предупреждений:  $WARNINGS"
  echo "Порог ошибок:    $([[ "$THRESHOLD" -eq 0 ]] && echo 'не задан' || echo "$THRESHOLD")"
  echo "------------------------------------------------------------"
  echo "Топ-$TOP ошибок (количество | сообщение):"
  if [[ -n "$TOP_ERRORS" ]]; then echo "$TOP_ERRORS"; else echo "  нет"; fi
  echo
  echo "Топ-$TOP предупреждений (количество | сообщение):"
  if [[ -n "$TOP_WARNINGS" ]]; then echo "$TOP_WARNINGS"; else echo "  нет"; fi
  echo "============================================================"
} > "$REPORT"

cat -- "$REPORT"
log_info "Отчёт сохранён: $REPORT (ошибок: $ERRORS, предупреждений: $WARNINGS)"

# Позицию сохраняем только после успешного формирования отчёта
if [[ -n "$STATE_FILE" ]]; then
  printf '%s\n' "$NEW_STATE" > "$STATE_FILE"
fi

# ---- Уведомление ------------------------------------------------------------
if (( THRESHOLD > 0 && ERRORS >= THRESHOLD )); then
  log_warn "Превышен порог ошибок: $ERRORS >= $THRESHOLD"
  if (( NO_NOTIFY == 0 )); then
    notify "[log_analyzer] $(hostname): $ERRORS ошибок в $(basename "$LOG")" "$(cat -- "$REPORT")"
  fi
  exit "$E_ALERT"
fi

exit "$E_OK"
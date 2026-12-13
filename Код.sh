#!/usr/bin/env bash
# =============================================================================
# lib/common.sh — общая библиотека функций для скриптов sysadmin-tools.
# Подключение: source "$BASE_DIR/lib/common.sh"
# Содержит: коды возврата, логирование, обработку ошибок, загрузку
#           конфигурации, проверку зависимостей, блокировку повторного
#           запуска и отправку уведомлений.
# =============================================================================

# Защита от повторного подключения
if [[ -n "${_COMMON_SH_LOADED:-}" ]]; then return 0; fi
_COMMON_SH_LOADED=1

# ---- Единые коды возврата ---------------------------------------------------
readonly E_OK=0        # успешное выполнение
readonly E_GENERAL=1   # общая ошибка
readonly E_USAGE=2     # неверные параметры / ошибка ввода / нет файла
readonly E_DEPS=3      # не найдена необходимая утилита
readonly E_PERM=4      # недостаточно прав
readonly E_LOCKED=5    # скрипт уже выполняется
readonly E_ALERT=10    # задача выполнена, но обнаружена проблема

SCRIPT_NAME="$(basename "$0" .sh)"
LOG_FILE=""

# ---- Логирование ------------------------------------------------------------
# Формат: 2026-12-13 10:00:00 [LEVEL] [script] сообщение
# INFO выводится в stdout (если не задан QUIET=1), WARN/ERROR — в stderr.
# Все сообщения дублируются в файл $LOG_FILE.
_log() {
  local level="$1"; shift
  local line
  line="$(date '+%F %T') [$level] [$SCRIPT_NAME] $*"
  if [[ "$level" == "ERROR" || "$level" == "WARN" ]]; then
    printf '%s\n' "$line" >&2
  elif [[ "${QUIET:-0}" -eq 0 ]]; then
    printf '%s\n' "$line"
  fi
  if [[ -n "$LOG_FILE" ]]; then
    printf '%s\n' "$line" >> "$LOG_FILE" 2>/dev/null || true
  fi
}
log_info()  { _log INFO  "$@"; }
log_warn()  { _log WARN  "$@"; }
log_error() { _log ERROR "$@"; }

# Завершение с сообщением об ошибке: die "текст" [код]
die() {
  local msg="$1" code="${2:-$E_GENERAL}"
  log_error "$msg"
  exit "$code"
}

# ---- Обработка непредвиденных ошибок ---------------------------------------
_on_err() {
  local rc="$1" line="$2" cmd="$3"
  log_error "Непредвиденная ошибка (код $rc) в строке $line: $cmd"
}
setup_traps() {
  trap '_on_err $? $LINENO "$BASH_COMMAND"' ERR
}

# ---- Подготовка каталогов логов и состояния --------------------------------
# Если системный каталог недоступен (запуск не от root) — используется
# каталог в домашней директории пользователя.
_prepare_dir() {
  local want="$1" fallback="$2"
  if mkdir -p -- "$want" 2>/dev/null && [[ -w "$want" ]]; then
    printf '%s\n' "$want"
  else
    mkdir -p -- "$fallback" || return 1
    printf '%s\n' "$fallback"
  fi
}

init_env() {
  LOG_DIR="$(_prepare_dir "${LOG_DIR:-/var/log/sysadmin-tools}" \
             "$HOME/.local/state/sysadmin-tools/log")" \
    || die "Не удалось создать каталог для логов" "$E_PERM"
  STATE_DIR="$(_prepare_dir "${STATE_DIR:-/var/lib/sysadmin-tools}" \
               "$HOME/.local/state/sysadmin-tools")" \
    || die "Не удалось создать каталог состояния" "$E_PERM"
  LOG_FILE="$LOG_DIR/${SCRIPT_NAME}.log"
}

# ---- Конфигурация -----------------------------------------------------------
# load_config "<путь из -c или пусто>"
# Если путь не задан — используется conf/tools.conf (если существует).
load_config() {
  local explicit="$1" default="$BASE_DIR/conf/tools.conf" file=""
  if [[ -n "$explicit" ]]; then
    file="$explicit"
    [[ -e "$file" ]] || die "Файл конфигурации не найден: $file" "$E_USAGE"
  elif [[ -e "$default" ]]; then
    file="$default"
  else
    return 0
  fi
  [[ -f "$file" ]] || die "Конфигурация не является обычным файлом: $file" "$E_USAGE"
  [[ -r "$file" ]] || die "Нет прав на чтение конфигурации: $file" "$E_PERM"
  bash -n "$file" 2>/dev/null || die "Синтаксическая ошибка в конфигурации: $file" "$E_USAGE"
  # shellcheck source=/dev/null
  source "$file"
}

# ---- Вспомогательные функции -----------------------------------------------
require_cmd() {
  local c
  for c in "$@"; do
    command -v "$c" >/dev/null 2>&1 || die "Не найдена необходимая утилита: $c" "$E_DEPS"
  done
}

is_uint() { [[ "${1:-}" =~ ^[0-9]+$ ]]; }

human_size() {
  if command -v numfmt >/dev/null 2>&1; then
    numfmt --to=iec --suffix=B "$1"
  else
    printf '%s B\n' "$1"
  fi
}

# Защита от параллельного запуска: acquire_lock [суффикс]
acquire_lock() {
  local lock_file="$STATE_DIR/${SCRIPT_NAME}${1:+_$1}.lock"
  if ! command -v flock >/dev/null 2>&1; then
    log_warn "flock не найден — защита от параллельного запуска отключена"
    return 0
  fi
  exec 9>"$lock_file"
  flock -n 9 || die "Скрипт уже выполняется (lock: $lock_file)" "$E_LOCKED"
}

# ---- Уведомления ------------------------------------------------------------
# notify "тема" "текст"
# Каналы: журнал (всегда), syslog (logger), e-mail (NOTIFY_EMAIL + mail),
#         Telegram (TELEGRAM_BOT_TOKEN + TELEGRAM_CHAT_ID + curl).
notify() {
  local subject="$1" body="${2:-}"
  log_warn "УВЕДОМЛЕНИЕ: $subject"

  if command -v logger >/dev/null 2>&1; then
    logger -t sysadmin-tools -p user.warning -- "$subject" 2>/dev/null || true
  fi

  if [[ -n "${NOTIFY_EMAIL:-}" ]]; then
    if command -v mail >/dev/null 2>&1; then
      printf '%s\n' "$body" | mail -s "$subject" "$NOTIFY_EMAIL" \
        || log_warn "Не удалось отправить e-mail на $NOTIFY_EMAIL"
    else
      log_warn "Утилита mail не установлена — e-mail не отправлен"
    fi
  fi

  if [[ -n "${TELEGRAM_BOT_TOKEN:-}" && -n "${TELEGRAM_CHAT_ID:-}" ]]; then
    if command -v curl >/dev/null 2>&1; then
      local text
      text="$(printf '%s\n%s' "$subject" "$body")"
      curl -fsS -m 10 -X POST \
        "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
        --data-urlencode "chat_id=${TELEGRAM_CHAT_ID}" \
        --data-urlencode "text=${text}" >/dev/null 2>&1 \
        || log_warn "Не удалось отправить уведомление в Telegram"
    else
      log_warn "curl не установлен — уведомление в Telegram не отправлено"
    fi
  fi
}
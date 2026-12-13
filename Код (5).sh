#!/usr/bin/env bash
# =============================================================================
# cleanup.sh — очистка временных файлов и каталогов.
#
# Удаляет файлы (и символические ссылки), подходящие под маску и не
# изменявшиеся дольше AGE дней, а также пустые устаревшие каталоги.
# Поддерживает сухой режим (-n), логирует каждый удалённый объект,
# не выходит за пределы файловой системы (-xdev) и отказывается
# работать с системными каталогами.
# =============================================================================
set -Eeuo pipefail

BASE_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$BASE_DIR/lib/common.sh"

usage() {
  cat <<EOF
Использование: $(basename "$0") [параметры]

  -p DIR     Каталог для очистки. Можно указывать несколько раз.
  -a DAYS    Удалять объекты старше DAYS дней (по умолчанию 7).
  -m MASK    Маска имён файлов, например '*.tmp' (по умолчанию '*').
  -n         Сухой режим (dry-run): только показать, что будет удалено.
  -K         Не удалять пустые каталоги.
  -c FILE    Файл конфигурации.
  -q         Тихий режим.
  -h         Справка.

Примеры:
  $(basename "$0") -p /tmp -a 7 -n
  $(basename "$0") -p /var/tmp/app -a 3 -m '*.cache'

Коды возврата: 0 — успех, 2 — неверные параметры / запрещённый каталог,
               4 — нет прав, 5 — уже запущен,
               10 — часть объектов удалить не удалось.
EOF
}

CLI_PATHS=(); CLI_AGE=""; CLI_PATTERN=""; CLI_DRY=""; CLI_CONFIG=""
KEEP_DIRS=0; QUIET=0

while getopts ":p:a:m:c:nKqh" opt; do
  case "$opt" in
    p) CLI_PATHS+=("$OPTARG") ;;
    a) CLI_AGE="$OPTARG" ;;
    m) CLI_PATTERN="$OPTARG" ;;
    c) CLI_CONFIG="$OPTARG" ;;
    n) CLI_DRY=1 ;;
    K) KEEP_DIRS=1 ;;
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

if (( ${#CLI_PATHS[@]} > 0 )); then
  PATHS=("${CLI_PATHS[@]}")
else
  PATHS=("${CLEANUP_PATHS[@]+"${CLEANUP_PATHS[@]}"}")
fi
AGE="${CLI_AGE:-${CLEANUP_AGE_DAYS:-7}}"
PATTERN="${CLI_PATTERN:-${CLEANUP_PATTERN:-*}}"
DRY_RUN="${CLI_DRY:-${CLEANUP_DRY_RUN:-0}}"

# ---- Проверка входных данных ------------------------------------------------
(( ${#PATHS[@]} > 0 )) || die "Не указан ни один каталог (-p или CLEANUP_PATHS)" "$E_USAGE"
is_uint "$AGE" || die "Возраст должен быть целым числом >= 0: '$AGE'" "$E_USAGE"
[[ "$DRY_RUN" == "0" || "$DRY_RUN" == "1" ]] || die "CLEANUP_DRY_RUN должен быть 0 или 1" "$E_USAGE"
[[ "$PATTERN" != */* ]] || die "Маска не должна содержать '/': '$PATTERN'" "$E_USAGE"

require_cmd find stat rm rmdir

# Каталоги, очистка которых запрещена
PROTECTED=( / /bin /boot /dev /etc /home /lib /lib32 /lib64 /media /mnt /opt
            /proc /root /run /sbin /srv /sys /usr /var /var/lib /var/log "$HOME" )

ABS_PATHS=()
for p in "${PATHS[@]}"; do
  if [[ ! -e "$p" ]]; then
    log_warn "Каталог не существует, пропущен: $p"
    continue
  fi
  [[ -d "$p" ]] || die "Не является каталогом: $p" "$E_USAGE"
  abs="$(readlink -f -- "$p")"
  for prot in "${PROTECTED[@]}"; do
    if [[ "$abs" == "$prot" ]]; then
      die "Отказ: очистка защищённого каталога '$abs' запрещена" "$E_USAGE"
    fi
  done
  if [[ "$DRY_RUN" == "0" && ! -w "$abs" ]]; then
    die "Нет прав на запись в каталог: $abs" "$E_PERM"
  fi
  ABS_PATHS+=("$abs")
done
(( ${#ABS_PATHS[@]} > 0 )) || die "Нет ни одного существующего каталога для очистки" "$E_USAGE"

acquire_lock

# ---- Очистка ----------------------------------------------------------------
MINUTES=$(( AGE * 1440 ))   # точный возраст в минутах (-mtime округляет)
COUNT_FILES=0; COUNT_DIRS=0; BYTES=0; FAILED=0
PREFIX=""
if [[ "$DRY_RUN" == "1" ]]; then PREFIX="[DRY-RUN] "; log_info "Включён сухой режим — ничего не удаляется"; fi

for dir in "${ABS_PATHS[@]}"; do
  log_info "${PREFIX}Обработка $dir: старше $AGE дн., маска '$PATTERN'"

  # Файлы и символические ссылки (ссылки не разыменовываются)
  while IFS= read -r -d '' f; do
    sz="$(stat -c %s -- "$f" 2>/dev/null || echo 0)"
    if [[ "$DRY_RUN" == "1" ]]; then
      log_info "[DRY-RUN] Будет удалён файл: $f ($(human_size "$sz"))"
    elif rm -f -- "$f" 2>/dev/null; then
      log_info "Удалён файл: $f ($(human_size "$sz"))"
    else
      log_warn "Не удалось удалить файл: $f"
      FAILED=$((FAILED + 1))
      continue
    fi
    COUNT_FILES=$((COUNT_FILES + 1))
    BYTES=$((BYTES + sz))
  done < <(find "$dir" -xdev -mindepth 1 \( -type f -o -type l \) \
             -name "$PATTERN" -mmin +"$MINUTES" -print0 2>>"$LOG_FILE")

  # Пустые устаревшие каталоги (от вложенных к внешним)
  if (( KEEP_DIRS == 0 )); then
    while IFS= read -r -d '' d; do
      if [[ "$DRY_RUN" == "1" ]]; then
        log_info "[DRY-RUN] Будет удалён пустой каталог: $d"
      elif rmdir -- "$d" 2>/dev/null; then
        log_info "Удалён пустой каталог: $d"
      else
        log_warn "Не удалось удалить каталог: $d"
        FAILED=$((FAILED + 1))
        continue
      fi
      COUNT_DIRS=$((COUNT_DIRS + 1))
    done < <(find "$dir" -xdev -mindepth 1 -depth -type d -empty \
               -mmin +"$MINUTES" -print0 2>>"$LOG_FILE")
  fi
done

log_info "${PREFIX}Итог: файлов — $COUNT_FILES, каталогов — $COUNT_DIRS, освобождено — $(human_size "$BYTES"), ошибок — $FAILED"

if (( FAILED > 0 )); then exit "$E_ALERT"; fi
exit "$E_OK"
#!/usr/bin/env bash
# =============================================================================
# backup.sh — резервное копирование файлов и каталогов.
#
# Полное (full) и инкрементальное (incremental) копирование на основе
# GNU tar --listed-incremental (snapshot-файл .snar в каталоге назначения).
# После создания архив проверяется (gzip -t, tar -t), рядом сохраняется
# контрольная сумма SHA-256. Архивы старше KEEP дней удаляются.
# =============================================================================
set -Eeuo pipefail

BASE_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$BASE_DIR/lib/common.sh"

usage() {
  cat <<EOF
Использование: $(basename "$0") [параметры]

  -s PATH    Источник (файл или каталог). Можно указывать несколько раз.
  -d DIR     Каталог назначения для архивов.
  -t TYPE    Тип копирования: full | incremental (по умолчанию full).
  -n NAME    Имя набора резервных копий (по умолчанию backup).
  -k DAYS    Удалять архивы набора старше DAYS дней (0 — не удалять).
  -c FILE    Файл конфигурации (по умолчанию conf/tools.conf).
  -D         Сухой режим: показать действия без создания архива.
  -q         Тихий режим: выводить только предупреждения и ошибки.
  -h         Справка.

Примеры:
  $(basename "$0") -s /etc -s /home/user/docs -d /backup -t full
  $(basename "$0") -s /var/www -d /backup -t incremental -n www -k 30

Восстановление: распаковать полный архив, затем все инкрементальные
по порядку с ключом --listed-incremental=/dev/null (см. README).

Коды возврата: 0 — успех, 1 — ошибка, 2 — неверные параметры,
               3 — нет утилиты, 4 — нет прав, 5 — уже запущен.
EOF
}

CLI_SOURCES=(); CLI_DEST=""; CLI_TYPE=""; CLI_NAME=""; CLI_KEEP=""; CLI_CONFIG=""
DRY_RUN=0; QUIET=0

while getopts ":s:d:t:n:k:c:Dqh" opt; do
  case "$opt" in
    s) CLI_SOURCES+=("$OPTARG") ;;
    d) CLI_DEST="$OPTARG" ;;
    t) CLI_TYPE="$OPTARG" ;;
    n) CLI_NAME="$OPTARG" ;;
    k) CLI_KEEP="$OPTARG" ;;
    c) CLI_CONFIG="$OPTARG" ;;
    D) DRY_RUN=1 ;;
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

# ---- Итоговые параметры: CLI > конфиг > значения по умолчанию --------------
if (( ${#CLI_SOURCES[@]} > 0 )); then
  SOURCES=("${CLI_SOURCES[@]}")
else
  SOURCES=("${BACKUP_SOURCES[@]+"${BACKUP_SOURCES[@]}"}")
fi
DEST="${CLI_DEST:-${BACKUP_DEST:-}}"
TYPE="${CLI_TYPE:-${BACKUP_TYPE:-full}}"
NAME="${CLI_NAME:-${BACKUP_NAME:-backup}}"
KEEP="${CLI_KEEP:-${BACKUP_KEEP_DAYS:-0}}"

# ---- Проверка входных данных ------------------------------------------------
(( ${#SOURCES[@]} > 0 )) || die "Не указан ни один источник (-s или BACKUP_SOURCES)" "$E_USAGE"
[[ -n "$DEST" ]] || die "Не указан каталог назначения (-d или BACKUP_DEST)" "$E_USAGE"
[[ "$TYPE" == "full" || "$TYPE" == "incremental" ]] \
  || die "Неверный тип копирования: '$TYPE' (допустимо: full | incremental)" "$E_USAGE"
[[ "$NAME" =~ ^[A-Za-z0-9._-]+$ ]] || die "Недопустимое имя набора: '$NAME'" "$E_USAGE"
is_uint "$KEEP" || die "Срок хранения должен быть целым числом >= 0: '$KEEP'" "$E_USAGE"

require_cmd tar gzip sha256sum find du df stat

ABS_SOURCES=()
for src in "${SOURCES[@]}"; do
  [[ -e "$src" ]] || die "Источник не существует: $src" "$E_USAGE"
  [[ -r "$src" ]] || die "Нет прав на чтение источника: $src" "$E_PERM"
  if [[ -d "$src" && ! -x "$src" ]]; then
    die "Нет прав на вход в каталог: $src" "$E_PERM"
  fi
  ABS_SOURCES+=("$(readlink -f -- "$src")")
done

if (( DRY_RUN == 0 )); then
  mkdir -p -- "$DEST" 2>/dev/null || die "Не удалось создать каталог назначения: $DEST" "$E_PERM"
  [[ -w "$DEST" ]] || die "Нет прав на запись в каталог назначения: $DEST" "$E_PERM"
fi
DEST="$(readlink -m -- "$DEST")"

# Пути внутри архива — относительно корня (без ведущего "/")
REL_SOURCES=()
for p in "${ABS_SOURCES[@]}"; do
  if [[ "$p" == "/" ]]; then REL_SOURCES+=("."); else REL_SOURCES+=("${p#/}"); fi
done

SNAR="$DEST/.${NAME}.snar"
if [[ "$TYPE" == "incremental" && ! -f "$SNAR" ]]; then
  log_warn "Полная копия набора '$NAME' не найдена — выполняется полное копирование"
  TYPE="full"
fi
TS="$(date '+%Y-%m-%d_%H-%M-%S')"
ARCHIVE="$DEST/${NAME}_${TYPE}_${TS}.tar.gz"

# ---- Сухой режим ------------------------------------------------------------
if (( DRY_RUN )); then
  log_info "[DRY-RUN] Тип копирования: $TYPE, набор: $NAME"
  log_info "[DRY-RUN] Источники: ${ABS_SOURCES[*]}"
  log_info "[DRY-RUN] Будет создан архив: $ARCHIVE"
  if (( KEEP > 0 )) && [[ -d "$DEST" ]]; then
    while IFS= read -r -d '' old; do
      log_info "[DRY-RUN] Будет удалён устаревший архив: $old"
    done < <(find "$DEST" -maxdepth 1 -type f -name "${NAME}_*.tar.gz" -mtime +"$KEEP" -print0)
  fi
  exit "$E_OK"
fi

acquire_lock "$NAME"

# ---- Проверка свободного места (оценка по несжатому объёму) ----------------
need_kb="$(du -sk -- "${ABS_SOURCES[@]}" 2>/dev/null | awk '{s += $1} END {print s + 0}')" || true
avail_kb="$(df -Pk -- "$DEST" | awk 'NR == 2 {print $4}')"
if is_uint "${need_kb:-}" && is_uint "${avail_kb:-}" && (( need_kb > avail_kb )); then
  log_warn "Возможно, не хватит места: данные ~$(human_size $((need_kb * 1024))), свободно $(human_size $((avail_kb * 1024)))"
fi

# ---- Создание архива ---------------------------------------------------------
# Сохраняем копию snapshot-файла, чтобы восстановить его при сбое
if [[ -f "$SNAR" ]]; then cp -p -- "$SNAR" "$SNAR.bak"; fi
if [[ "$TYPE" == "full" ]]; then rm -f -- "$SNAR"; fi

log_info "Начато копирование ($TYPE) набора '$NAME': ${ABS_SOURCES[*]} -> $ARCHIVE"

rc=0
tar --create --gzip \
    --file="$ARCHIVE" \
    --listed-incremental="$SNAR" \
    --exclude="${DEST#/}" \
    -C / "${REL_SOURCES[@]}" 2>>"$LOG_FILE" || rc=$?

case "$rc" in
  0) ;;
  1) log_warn "Некоторые файлы изменились во время копирования (tar: код 1), архив создан" ;;
  *)
    rm -f -- "$ARCHIVE"
    if [[ -f "$SNAR.bak" ]]; then mv -f -- "$SNAR.bak" "$SNAR"; fi
    notify "[backup] ОШИБКА на $(hostname)" \
           "Не удалось создать архив набора '$NAME' (tar: код $rc). Подробности: $LOG_FILE"
    die "tar завершился с ошибкой (код $rc)" "$E_GENERAL"
    ;;
esac
rm -f -- "$SNAR.bak"

# ---- Проверка целостности и контрольная сумма -------------------------------
if ! gzip -t -- "$ARCHIVE" 2>>"$LOG_FILE" || ! tar -tzf "$ARCHIVE" >/dev/null 2>>"$LOG_FILE"; then
  notify "[backup] Повреждён архив на $(hostname)" "Архив не прошёл проверку: $ARCHIVE"
  die "Архив повреждён: $ARCHIVE" "$E_GENERAL"
fi
( cd -- "$DEST" && sha256sum -- "$(basename "$ARCHIVE")" > "$(basename "$ARCHIVE").sha256" )

size="$(stat -c %s -- "$ARCHIVE")"
log_info "Архив создан и проверен: $ARCHIVE ($(human_size "$size"))"

# ---- Ротация -----------------------------------------------------------------
if (( KEEP > 0 )); then
  while IFS= read -r -d '' old; do
    rm -f -- "$old" "$old.sha256"
    log_info "Удалён устаревший архив: $old"
  done < <(find "$DEST" -maxdepth 1 -type f -name "${NAME}_*.tar.gz" -mtime +"$KEEP" -print0)
fi

log_info "Резервное копирование завершено успешно"
exit "$E_OK"
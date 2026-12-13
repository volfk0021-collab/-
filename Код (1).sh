# =============================================================================
# conf/tools.conf — конфигурация sysadmin-tools (синтаксис bash).
# Параметры командной строки имеют приоритет над значениями из этого файла.
# =============================================================================

# ---- Общие ------------------------------------------------------------------
LOG_DIR="${LOG_DIR:-/var/log/sysadmin-tools}"     # каталог логов
STATE_DIR="${STATE_DIR:-/var/lib/sysadmin-tools}" # состояние, lock-файлы
NOTIFY_EMAIL=""              # e-mail для уведомлений (нужна утилита mail)
TELEGRAM_BOT_TOKEN=""        # токен Telegram-бота (необязательно)
TELEGRAM_CHAT_ID=""          # id чата Telegram (необязательно)

# ---- backup.sh --------------------------------------------------------------
BACKUP_SOURCES=( "/etc" "/home" )
BACKUP_DEST="/backup"
BACKUP_TYPE="incremental"    # full | incremental
BACKUP_NAME="server"         # имя набора копий (буквы, цифры, . _ -)
BACKUP_KEEP_DAYS=30          # 0 — не удалять старые архивы

# ---- log_analyzer.sh --------------------------------------------------------
LOG_ANALYZE_FILE="/var/log/syslog"
REPORT_DIR="/var/log/sysadmin-tools/reports"
ERROR_PATTERN='\b(error|fatal|fail(ed|ure)?|crit(ical)?|emerg|alert)\b'
WARN_PATTERN='\b(warn(ing)?)\b'
ERROR_THRESHOLD=10           # порог ошибок для уведомления (0 — отключено)
TOP_COUNT=10                 # сколько самых частых сообщений выводить

# ---- service_check.sh -------------------------------------------------------
SERVICES=(
  "127.0.0.1:22"
  "8.8.8.8:53"
  "https://example.com"
)
CHECK_TIMEOUT=5              # таймаут одной проверки, сек
CHECK_ATTEMPTS=3             # число попыток до признания сервиса недоступным

# ---- cleanup.sh -------------------------------------------------------------
CLEANUP_PATHS=( "/tmp" "/var/tmp" )
CLEANUP_AGE_DAYS=7
CLEANUP_PATTERN='*'
CLEANUP_DRY_RUN=0            # 1 — только показать, что будет удалено
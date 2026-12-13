# =============================================================================
# Задания cron для sysadmin-tools (формат пользовательского crontab).
# Установка:  (crontab -l 2>/dev/null; cat cron/sysadmin-tools.cron) | crontab -
# Проверка:   crontab -l
# Скрипты запускаются с ключом -q: cron отправит письмо на MAILTO
# только при появлении предупреждений и ошибок (stderr).
# =============================================================================
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
MAILTO=root

# Полная резервная копия — по воскресеньям в 02:00
0 2 * * 0     /opt/sysadmin-tools/backup.sh -t full -q

# Инкрементальная резервная копия — с понедельника по субботу в 02:00
0 2 * * 1-6   /opt/sysadmin-tools/backup.sh -t incremental -q

# Анализ системного лога — каждый час, только новые строки
5 * * * *     /opt/sysadmin-tools/log_analyzer.sh -f /var/log/syslog -i -q > /dev/null

# Проверка доступности сервисов — каждые 5 минут
*/5 * * * *   /opt/sysadmin-tools/service_check.sh -q

# Очистка временных файлов — ежедневно в 03:30
30 3 * * *    /opt/sysadmin-tools/cleanup.sh -q
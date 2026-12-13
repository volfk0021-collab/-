# sysadmin-tools — набор Bash-скриптов для автоматизации администрирования

## Состав
| Скрипт | Назначение |
|---|---|
| `backup.sh` | Полное/инкрементальное резервное копирование, проверка архива, SHA-256, удаление старых архивов |
| `log_analyzer.sh` | Подсчёт ошибок и предупреждений в логе, отчёт, уведомление при превышении порога |
| `service_check.sh` | Проверка доступности сервисов по host:port и URL, уведомления о сбое и восстановлении |
| `cleanup.sh` | Удаление устаревших временных файлов, dry-run, защита системных каталогов |
| `lib/common.sh` | Общие функции: логирование, ошибки, конфигурация, уведомления |
| `conf/tools.conf` | Конфигурация по умолчанию |

## Требования
Linux, bash 4.4+, GNU coreutils, GNU tar, gzip, findutils, grep, sed.
Необязательно: curl (HTTP-проверки, Telegram), mail (e-mail), flock, logger, python3 (тесты).

## Установка
```bash
sudo cp -r sysadmin-tools /opt/
sudo chmod +x /opt/sysadmin-tools/*.sh /opt/sysadmin-tools/tests/*.sh
sudo nano /opt/sysadmin-tools/conf/tools.conf
```

## Параметризация
Каждый скрипт принимает ключи командной строки (справка: `-h`) и читает
`conf/tools.conf` или файл из `-c FILE`. Приоритет: ключи > конфиг > значения по умолчанию.

## Примеры
```bash
./backup.sh -s /etc -s /home/user -d /backup -t full -n srv -k 30
./backup.sh -s /etc -s /home/user -d /backup -t incremental -n srv
./log_analyzer.sh -f /var/log/syslog -T 20 -i
./service_check.sh -t 127.0.0.1:22 -t https://example.com -T 3 -a 2
./cleanup.sh -p /tmp -a 7 -n          # сначала посмотреть
./cleanup.sh -p /tmp -a 7             # затем удалить
```

## Восстановление из резервной копии
```bash
mkdir /restore
tar -xzf /backup/srv_full_2026-12-06_02-00-00.tar.gz -C /restore --listed-incremental=/dev/null
for f in /backup/srv_incremental_*.tar.gz; do
  tar -xzf "$f" -C /restore --listed-incremental=/dev/null
done
```
Инкрементальные архивы применяются по порядку после последней полной копии.
Срок хранения (-k) должен быть больше периода между полными копиями.

## Коды возврата
| Код | Значение |
|---|---|
| 0 | Успех |
| 1 | Общая ошибка |
| 2 | Неверные параметры / отсутствует файл |
| 3 | Не найдена утилита |
| 4 | Недостаточно прав |
| 5 | Скрипт уже выполняется |
| 10 | Выполнено, но обнаружена проблема (сервис недоступен, превышен порог ошибок, не всё удалено) |

## Логи
`/var/log/sysadmin-tools/<скрипт>.log` или, если нет прав,
`~/.local/state/sysadmin-tools/log/<скрипт>.log`.

## Расписание
```bash
(crontab -l 2>/dev/null; cat cron/sysadmin-tools.cron) | crontab -
crontab -l
grep CRON /var/log/syslog     # проверка срабатывания заданий
```

## Тестирование
```bash
./tests/run_tests.sh
```

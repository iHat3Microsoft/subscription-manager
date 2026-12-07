# Архитектурный план: Zero-Downtime миграция Hysteria 2 на раздельные ключи

## 1. Текущее состояние и проблема
- На действующих нодах все пользователи делят единый статический пароль (`auth.type: password`), заданный в `/etc/hysteria/config.yaml`.
- Компрометация одного ключа или утечка подписки вынуждает менять пароль на сервере одновременно для всей базы, разрывая доступ всем клиентам до обновления конфигурации.
- При переходе на персональные ключи клиенты обновляют подписку асинхронно (обычно в течение 24–48 часов), поэтому одномоментная замена `auth.type: password` на `auth.type: userpass` сломает всех необновившихся клиентов.

---

## 2. Проверка исходников `apernet/hysteria` v2: почему `userpass` не работает в Фазе 1

По проверенному коду upstream `apernet/hysteria` v2:

1. **Почему `auth.type: userpass` НЕ может принимать старый общий пароль (`extras/auth/userpass.go`, `splitUserPass`):**
   - Встроенный валидатор `userpass` разбивает строку `auth` от клиента по разделителю `:` (`splitUserPass`) на пару `(user, password)`.
   - Если клиент передаёт старый общий пароль **без двоеточия** (как было при `auth.type: password`), `splitUserPass` немедленно отклоняет запрос — даже если добавить в `userpass:` запись вида `legacy_password: ""`.
   - Кроме того, сравнение имён пользователей в `userpass` **нечувствительно** к регистру (`NewUserPassAuthenticator` и `splitUserPass` приводят имя к нижнему регистру, хотя пароль сравнивается точно).

2. **Точная схема `auth.type: command` (`app/cmd/server.go`, `extras/auth/command.go`):**
   - Структура `serverConfigAuth` принимает **плоскую строку** `command:` внутри `auth:`, а не вложенную карту `{dir, cmd}`:
     ```yaml
     auth:
       type: command
       command: /etc/hysteria/auth.sh
     ```
   - При подключении клиента Hysteria запускает `<command> <addr> <auth_string> <tx_uint64>` (где `<auth_string>` передаётся в `$2`).
   - Код возврата `0` разрешает подключение, а обрезанный `stdout` становится идентификатором пользователя в логах и `trafficStats`. Ненулевой код возврата отклоняет аутентификацию.

3. **Точная схема `trafficStats` (`app/cmd/server.go`, `extras/trafficlogger/http.go`):**
   ```yaml
   trafficStats:
     listen: 127.0.0.1:9999
     secret: "<random_secret>"
   ```
   - Эндпоинты:
     - `GET /traffic` → `{"user": {"tx": uint64, "rx": uint64}}`
     - `GET /online` → `{"user": int}`
   - Авторизация — через **сырой заголовок** `Authorization: <secret>` (без префикса `Bearer `).

---

## 3. Архитектура бесшовной 3-фазной миграции (`migrate_hy2_auth.sh`)

```
[Фаза 0: password] ──(phase1)──▶ [Фаза 1: command + trafficStats] ──(24–48ч, stats)──▶ [Фаза 3: userpass]
     общий пароль                 legacy_password -> "legacy"                            только users.db
                                  users.db (user:pass) -> "<user>"                       legacy удалён
```

В переходной Фазе 1 `/etc/hysteria/auth.sh` (POSIX `/bin/sh`, права `750 root:<svc_group>`) проверяет `$2`:
1. Если `/etc/hysteria/legacy_password` (`640`) существует и `$2` точно совпадает с ним (без завершающих CR/LF) → печатает `legacy` и выходит с кодом `0`.
2. Иначе, если `$2` имеет вид `user:pass` → сравнивает `user` (без учёта регистра) и точный пароль (всё после первого `:`) со строками `/etc/hysteria/users.db` (`640`); при совпадении печатает имя пользователя в нижнем регистре и выходит с кодом `0`.
3. В остальных случаях выходит с кодом `1`.

---

## 4. Runbook: команды и этапы

### Фаза 1: Включение dual-auth (`command`) и выпуск персональных ключей
```bash
# Предварительный просмотр без изменений на сервере:
./migrate_hy2_auth.sh phase1 <ssh-target> --dry-run

# Боевой запуск (перезапишет старые общие ключи на nether2 и пересоберёт подписки):
./migrate_hy2_auth.sh phase1 <ssh-target> --force
```
Полезные флаги `phase1`:
- `--nether HOST` (по умолчанию `nether2`), `--data-dir PATH` (по умолчанию `/opt/subscription-manager/data`)
- `--users u1,u2` — явный список пользователей вместо чтения каталогов с `$NETHER_HOST:$DATA_DIR`
- `--name FILENAME`, `--category foreign|ru` (по умолчанию `foreign` и автоимя по алиасу, как в `sub_hy2.sh`)
- `--stats-port PORT` (по умолчанию `9999`)
- `--skip-upload`, `--skip-build`, `--test-build` (`buildvpn test`), `--force`, `--dry-run`, `-i`, `-p`, `--password`

Что делает `phase1`:
1. Подключается по SSH (`ControlMaster`) и инициализирует `sudo`.
2. Читает `/etc/hysteria/config.yaml`:
   - Если уже `auth.type: userpass` — сообщает, что миграция завершена, и выходит с кодом `0`.
   - Если `auth.type: password` — извлекает `auth.password` (включая значения в одиночных/двойных кавычках или без кавычек), порт `listen:`, домен `acme.domains[0]` или параметры `tls:` (выставляет `insecure=1` только для self-signed / `tls` без валидного домена).
   - Если уже `auth.type: command` — работает идемпотентно: сохраняет `/etc/hysteria/legacy_password` и добавляет только недостающих пользователей в `/etc/hysteria/users.db`, не меняя пароли уже мигрированных пользователей.
3. Генерирует 24-символьные `[A-Za-z0-9]` пароли для новых пользователей, записывает `/etc/hysteria/users.db` (`640`), `/etc/hysteria/legacy_password` (`640`) и `/etc/hysteria/auth.sh` (`750`) с корректным `chown` на группу сервиса `hysteria-server.service`.
4. **Pre-restart self-test** от имени пользователя сервиса (`su -s /bin/sh <svc_user>`) **до изменения `config.yaml`**: проверяет, что `auth.sh` принимает `legacy` (`stdout == legacy`), принимает реальную пару `user:pass` (`stdout == lower(user)`), отклоняет неверный пароль `user:wrong` и отклоняет произвольную строку без `:`. При любом сбое прерывает работу до правки `config.yaml`.
5. Создаёт резервную копию `/etc/hysteria/config.yaml.bak.<YYYYMMDD_HHMMSS>`, точечно заменяет блок `auth:` (сохраняя `listen:`, `acme:`, `tls:`, `masquerade:`, `outbounds:`, `acl:` и комментарии) и добавляет `trafficStats` (если его ещё нет, сохраняя секрет в `/etc/hysteria/stats_secret` `600`).
6. Перезапускает `hysteria-server.service` и проверяет `systemctl is-active`; при ошибке автоматически откатывает резервную копию и перезапускает сервис.
7. Сохраняет ссылки `hysteria2://<user>:<pass>@<endpoint>:<port>?sni=<sni>[&insecure=1]#<label>` в `./out_keys/<ssh-target>/<user>.txt` (`umask 077`, без вывода секретов в stdout), загружает их на `$NETHER_HOST:$DATA_DIR/<user>/<category>/<name>` (атомарно через `mv -f` при `--force` или с защитой `test ! -e` без `--force`) и запускает `buildvpn` (или `buildvpn test` с `--test-build`).

### Фаза 2: Мониторинг перехода клиентов (24–48 часов)
```bash
./migrate_hy2_auth.sh stats <ssh-target>
```
- Запрашивает `http://127.0.0.1:<port>/traffic` и `/online` по SSH с заголовком `Authorization: <secret>`.
- Выводит отсортированную таблицу `User | Online | TX | RX | Total` и явный статус по `legacy` (есть ли активные сессии или накопленный трафик).
- Переходить к Фазе 3 рекомендуется, когда у `legacy` `Online == 0` и трафик перестал расти.

### Фаза 3: Переход на нативный `userpass` и отзыв общего пароля
```bash
# Предпросмотр:
./migrate_hy2_auth.sh phase3 <ssh-target> --dry-run

# Боевое переключение:
./migrate_hy2_auth.sh phase3 <ssh-target>
```
Что делает `phase3`:
1. Сначала проверяет `stats`; если у `legacy` есть активные сессии (`Online > 0`), выводит громкое предупреждение и запрашивает подтверждение (или пропускает запрос с `--yes`).
2. Создаёт резервную копию `/etc/hysteria/config.yaml.bak.<ts>`.
3. Заменяет только блок `auth:` на нативный `auth.type: userpass` из `/etc/hysteria/users.db` (сохраняя `listen:`, `acme:`/`tls:`, `masquerade:`, `trafficStats:` и остальные секции).
4. Перезапускает `hysteria-server.service` и проверяет `is-active` (с автоматическим откатом из бэкапа при ошибке).
5. После успешного старта удаляет `/etc/hysteria/legacy_password` и `/etc/hysteria/auth.sh`.

### Экстренный откат
```bash
./migrate_hy2_auth.sh rollback <ssh-target>
```
Находит последний `/etc/hysteria/config.yaml.bak.*`, восстанавливает его в `/etc/hysteria/config.yaml` (при необходимости пересоздаёт `/etc/hysteria/auth.sh`, если откат идёт на конфиг Фазы 1 после Фазы 3) и перезапускает `hysteria-server.service`.

---

## 5. Предохранители от случайного затирания (`deploy_hy2.sh`, `gen_hy2.sh`, `sub_hy2.sh`)
- `deploy_hy2.sh` и `gen_hy2.sh` перед записью `/etc/hysteria/config.yaml` проверяют удалённый `auth.type`: если на сервере активен `password` или `command`, скрипты завершаются с ошибкой и напоминанием использовать `./migrate_hy2_auth.sh`, если только не передан флаг `--allow-password-overwrite`.
- В `sub_hy2.sh` исправлена загрузка с `--force`: при `FORCE=1` файлы на `$NETHER_HOST` атомарно заменяются через `mv -f` вместо падения на проверке `test ! -e`.

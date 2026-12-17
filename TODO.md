# TODO — Mihomo Subscription Manager

## v0.2-minimal (готов к merge в master) — 82d936c

### Что вошло
- **`tun.exclude-package: [526 RU пакетов]`** — legiz-список (Сбер, ВК, Авито, Яндекс, Озон, Wildberries, банки, операторы и т.д.). На Android — нативно (эквивалент системной галки «Запретить выбранные приложения»). На десктопе — игнорируется клиентом, fallback на `RULE-SET,ru_apps,DIRECT` (process-name).
- **`default-nameserver: [8.8.8.8, 1.1.1.1, 9.9.9.9]`** — Quad9 в конце, как запасной DNS.
- **`custom.yaml: tun-exclude-packages: [...]`** — per-user override (если юзер хочет свой список).

### Что НЕ вошло (уже было в master, не дублировал)
- AI-правило (`🤖 AI (Нейронки)`) — одиночное, дубля нет.
- Google-селектор (`🔎 Google`) — уже есть в `fd7d3b7`.
- Roblox убран, Steam DIRECT первым, Discord/YouTube с DIRECT — всё из твоих коммитов.

### Что НЕ вошло (dev-эксперименты, не доказано)
- `tun.exclude-package` (там тоже есть, но в dev — другие DNS, fake-ip→redir-host, lgbm и т.д.)
- `tun.smart` / `uselightgbm` — нет в mihomo for Android / FlClash / Clash Verge / NekoBox. PR #2711 open.
- Telegram-процесс-нейм (`PROCESS-NAME-REGEX,(?i).*telegram.*`) — не доказано, что лечит redmi/mido.
- DNS через PROXY (`respect-rules: true`, `nameserver-policy` для archlinux/omarchy) — не доказано.
- `route-exclude-address: 198.18.0.0/15` — убирать не нужно (master уже в порядке).

## План тестирования v0.2-minimal

1. Сделать `git pull` на сервере (или смерджить ветку).
2. Запустить `node src/build.js` — посмотреть в логе `[info] loaded 526 RU package(s)`.
3. Открыть сгенерированный конфиг, убедиться что есть `tun.exclude-package: [526 ...]` и `default-nameserver: [..., 9.9.9.9]`.
4. Раздать юзерам (1-2 человека), посмотреть:
   - RU-приложения (Сбер, ВК, Авито) — не ругаются на VPN?
   - Все ли сервисы работают как раньше (без регрессий)?
5. Если ок — merge в master, остальным юзерам.

## Открытые вопросы (после теста)

- Влияет ли 526 пакетов в exclude-package на производительность TUN на слабых Android (redmi 15)?
- Quad9 из РФ работает нормально или тоже блокируется DPI?
- Если у юзера 526 пакетов не помещаются в один exclude (Android-лимит) — что делать? (legiz-источник можно резать пополам).

## Связанные ветки
- `dev` — эксперименты с DNS / fake-ip / lgbm. Не для прода.
- `v0.2-minimal` ← **эта ветка**, готова к merge.
- `master` ← то, на чём работают юзеры сейчас.

---

## Сделано (коммиты на master)

- **`0d3e4d1` — убрать Steam и Google из генератора** (src/build.js).
  Удалены proxy-groups `🎮 Steam`, `🔎 Google`; rule-providers `steam`, `geosite-google`, `google-geoip`; соответствующие rules. Вернуть — `git revert 0d3e4d1`.
- **`2a02d7b` — fallback timeout 5000ms → 2500ms.** Юзеры жаловались на долгое переключение при лаге.
- **`4bf1d4f` — proxy-provider health-check interval 600s → 180s.** Быстрее детектится мёртвый сервер.

## Будущие оптимизации стабильности (не сделано, требует обсуждения)

### Telegram-флап (онлайн/оффлайн/онлайн)
- Симптом: телега грузит несколько секунд, потом несколько секунд оффлайн, потом снова грузит.
- Группа `➤ Telegram` завязана на `🌍 Иностранные серверы` (= fallback-группа). При лаге сервера fallback переключается → телега рвёт соединение.
- Варианты:
  1. Посадить `➤ Telegram` на `♻️ Резерв (RU -> EU)` (fallback RU→EU) — больше живых альтернатив.
  2. Посадить на статику (один конкретный сервер) — нет переключений, но нет отказоустойчивости.
  3. Оставить как есть, но понимать что это следствие fallback-переключений, а не баг телеги.

### ~~`fake-ip-filter` для Telegram~~ [ВЫПОЛНЕНО]
- `+.telegram.org` и `+.t.me` удалены из `fake-ip-filter` (коммит `8e32673`) — Telegram резолвится через `fake-ip`.

### DoH через 8.8.8.8 / cloudflare-dns.com
- Сейчас `nameserver: ['https://8.8.8.8/dns-query', 'https://cloudflare-dns.com/dns-query']`.
- DoH из РФ лагает и периодически режется DPI → медленный резолв → «телега грузит несколько секунд».
- Вариант:
  - **A.** Plain DNS: `nameserver: ['1.1.1.1', '8.8.8.8']` + `default-nameserver: ['1.1.1.1', '8.8.8.8']` (bootstrap).
  - **B.** DoT: `nameserver: ['tls://8.8.8.8:853', 'tls://1.1.1.1:853']`.
  - **C.** Резолв только DNS-серверами Amnezia (которые зашиты в ключах, `172.x.x.254`). Нельзя ставить в `nameserver` напрямую — эти адреса недостижимы ДО поднятия туннеля; но можно через `nameserver-policy` после поднятия. Сложно, не для минимальной правки.

### ~~`tcp-concurrent: true` на мобильных~~ [ВЫПОЛНЕНО]
- Отключено глобально (`'tcp-concurrent': false` в `src/build.js`) — снижает паразитные параллельные TCP-рукопожатия на мобильных сетях и при работе с multi-IP CDN.

### Объединить WhatsApp + Instagram + Facebook → один селектор «Meta»
- Сейчас 3 отдельных proxy-group (`📞 WhatsApp`, `📸 Instagram & Threads`, `👥 Facebook`) и 4 rule-provider (`geosite-instagram`, `geosite-facebook`, `geosite-meta`, `whatsapp-domains`, `facebook-ips`).
- Предложение: один селектор `👥 Meta`, правило `OR,((RULE-SET,geosite-meta),(RULE-SET,whatsapp-domains),(RULE-SET,facebook-ips),(IP-ASN,32934)),👥 Meta`.
- Минус: юзер теряет гранулярность (нельзя пустить WA через один сервер, Instagram через другой). Если гранулярность не нужна — упрощает конфиг и убирает дублирующие правила.

### `health-check url: gstatic.com/generate_204`
- Нормально в целом, но `gstatic.com` ресолвится через Google — может лагать в РФ. Альтернатива — `https://www.google.com/generate_204` или `http://cp.cloudflare.com/generate_204`. Не критично.

### Падение при переключении между сетями (Wi-Fi ↔ мобильная)
- Общая проблема: при смене сети TUN-интерфейс остаётся, но все Established-соединения рвутся. Это не баг конфига, это свойство TCP/QUIC.
- Mihomo при `auto-detect-interface: true` должен подхватить новый интерфейс, но fallback-группы при этом могут уйти в таймаут на целые `timeout` ms (сейчас 2500ms — уже лучше, было 5000ms).
- Снижение fallback timeout уже частично лечит. Дальнейшие шаги:
  - Уменьшить `interval` у fallback-групп до 60-120s (быстрее переоценка доступности).
  - Добавить ` tolerance: 500 ` в fallback? (опция mihomo — wait ms перед переключением, сглаживает единичные лаги).

### `unified-delay: true` + `lazy: true`
- Уже включено — правильная связка. Не трогать.

---

## 2026-09-22 — Пакет улучшений VPN-сервиса

### Порядок выполнения
1. Photopea → my-rules.yaml
2. Health-check + убрать Москву + скрыть селекторы → build.js
3. ru-app-list TTL-автообновление → build.js
4. AWG 3.x парсер → parsers.js
5. IPv6 утечки → build.js
6. Google обратно → build.js + my-rules.yaml
7. legiz ru-bundle/rknasnblock → build.js
8. GitLab CI/CD → .gitlab-ci.yml
9. AWG 3.0 gen.sh wrapper → инструкция

---

### [HIGH-1] Health-check менее агрессивный + убрать Москву + скрыть селекторы

**Файл:** `src/build.js`

**Проблема:** Fallback-группы пингуют gstatic каждые 60 сек. Если gstatic
не отвечает (а сервер жив), fallback считает сервер мёртвым → рвёт соединение.
Юзеры выбирают Москву в селекторах где она бесполезна.
Слишком много видимых селекторов — путает юзеров.

**Health-check URL:** Оставляем `gstatic.com/generate_204`. По ресёрчу:
gstatic из РФ периодически режется DPI, но Cloudflare блокируется не реже.
Google CDN стабильнее в РФ. Проблема не в URL а в агрессивности пинга.

**Что менять:**

A) Proxy-provider health-check (строки 238-253 в build.js):
   - `interval: 600` → `900` (15 мин вместо 10)
   - Добавить `lazy: true` — пинговать только при первом использовании

B) Fallback-группы (строки 259-287):
   - `interval: 60` → `300` (5 мин — "пингануть 1 раз, перепинговать если упал")
   - `max-failed-times: 3` → `5`
   - Добавить `lazy: true` во все 3 fallback-группы

C) Убрать `ru_servers` из `use:` ВСЕХ select-групп кроме:
   - `💬 Discord` — оставить (через `♻️ Резерв (RU -> EU)`)
   - `▶️ YouTube` — оставить (через `♻️ Резерв (RU -> EU)`)
   - `🇷🇺 Российские серверы` — оставить (его назначение)
   - Скрытые fallback `♻️ Автовыбор (Россия)` / `♻️ Резерв` — оставить

   Убрать `ru_servers` из use: И `🇷🇺 Российские серверы` из proxies: у:
   `🚫 Заблокированные сайты (RU)`, `🔞 18+`, `🚫 Реклама`,
   `🌐 Остальной трафик`, `📞 WhatsApp`, `📸 Instagram`, `➤ Telegram`,
   `🎵 TikTok`, `🤖 AI`, `👾 Brawl Stars`, `👥 Facebook`,
   `🎮 Игры (DIRECT)`, `📋 My Rules`.

D) Скрыть большинство селекторов (`hidden: true`).
   Видимые (hidden: false или без hidden) ТОЛЬКО:
   - `🌍 Иностранные серверы`
   - `🌐 Остальной трафик (MATCH)`
   - `🚫 Реклама`
   Всё остальное hidden: true:
   `🚫 Заблокированные сайты`, `🔞 18+`, `💬 Discord`, `📞 WhatsApp`,
   `▶️ YouTube`, `📸 Instagram`, `➤ Telegram`, `🎵 TikTok`,
   `🤖 AI`, `👾 Brawl Stars`, `👥 Facebook`, `🇷🇺 Российские серверы`,
   `🎮 Игры`, `📋 My Rules`.

---

### [HIGH-2] Photopea в my-rules.yaml

**Файл:** `my-rules.yaml`

Добавить в конец payload:
```yaml
# Photopea (онлайн фоторедактор)
- DOMAIN-SUFFIX,photopea.com
- DOMAIN-KEYWORD,photopea
```

---

### [HIGH-3] Автообновление ru-app-list (TTL)

**Файл:** `src/build.js`, функция `loadRuPackages()` (строки 25-43)

**Текущее:** build.js скачивает ru-app-list.yaml с legiz 1 раз в
`data/.ru-app-list.yaml` и больше не обновляет. Список 530+ PROCESS-NAME.
Источник: `https://raw.githubusercontent.com/legiz-ru/mihomo-rule-sets/main/other/ru-app-list.yaml`
Это тот же список что в runtime rule-provider `ru_apps` (строка 556).
Дублирование нужно: tun.exclude-package (Android) + RULE-SET ru_apps (десктоп).

**Что менять:**
- Добавить TTL-проверку в `loadRuPackages()`:
  если `fs.statSync(RU_APP_LIST_CACHE).mtime` старше 7 дней → перескачать.
- При ошибке скачивания — использовать старый кэш (graceful degradation).
- Логировать `[info] ru-app-list cache expired, re-downloading...`

---

### [HIGH-4] Поддержка AWG 3.x в парсере

**Файл:** `src/parsers.js`

**Источник:** Коммит `f24241f` в `123jjck/mihomo-configurator` (app/parsers.js).
Клон апстрима уже в `~/mihomo-antigravity/mihomo-configurator/`.

**Что нового в AWG 3.x (mihomo поддерживает с недавних версий):**

AWG 3.0 добавил поля в [Interface]:
  `HeaderProtectionKey` → `header-protection-key` (строка, base64)
  `ContentPaddingAddition` → `content-padding-addition` (int или range "0-32")
  `RekeyAfterTime` → `rekey-after-time` (int или range)
  `RekeyTimeout` → `rekey-timeout` (int или range)
  `RejectAfterTime` → `reject-after-time` (int или range)
  `KeepaliveTimeout` → `keepalive-timeout` (int или range)
  `MaxHandshakeAttempts` → `max-handshake-attempts` (int или range)

AWG 3.1 добавил:
  `RandomTrailers` → `random-trailers` (bool)
  `DisableCookies` → `disable-cookies` (bool)

AWG 3.x УБРАЛ (v3 device отвергает, crashing if present):
  `J1`, `J2`, `J3`, `Itime` — помечены `legacyOnly`

КРИТИЧНО: для v3 ОБЯЗАТЕЛЬНО `version: 3` в `amnezia-wg-option`,
иначе mihomo запустит legacy AWG device и упадёт.

**Что менять в parsers.js (портирование из апстрима):**

1. Заменить ручные if-ы в `collectAwgOptions()` (строки 733-769) на
   массив `AWG_FIELD_SPECS` с метаданными:
   ```js
   const AWG_FIELD_SPECS = [
     { key: 'Jc', out: 'jc', parse: asAwgInt },
     { key: 'Jmin', out: 'jmin', parse: asAwgInt },
     // ... все старые поля ...
     { key: 'J1', out: 'j1', parse: normalizeAwgValue, v15: true, legacyOnly: true },
     { key: 'Itime', out: 'itime', parse: asAwgInt, v15: true, legacyOnly: true },
     // v3 новые:
     { key: 'HeaderProtectionKey', out: 'header-protection-key', parse: normalizeAwgValue, v3: true },
     { key: 'ContentPaddingAddition', out: 'content-padding-addition', parse: asAwgIntOrRange, v3: true },
     { key: 'RekeyAfterTime', out: 'rekey-after-time', parse: asAwgIntOrRange, v3: true },
     { key: 'RekeyTimeout', out: 'rekey-timeout', parse: asAwgIntOrRange, v3: true },
     { key: 'RejectAfterTime', out: 'reject-after-time', parse: asAwgIntOrRange, v3: true },
     { key: 'KeepaliveTimeout', out: 'keepalive-timeout', parse: asAwgIntOrRange, v3: true },
     { key: 'MaxHandshakeAttempts', out: 'max-handshake-attempts', parse: asAwgIntOrRange, v3: true },
     { key: 'RandomTrailers', out: 'random-trailers', parse: asAwgBool, v3: true, v31: true },
     { key: 'DisableCookies', out: 'disable-cookies', parse: asAwgBool, v3: true, v31: true },
   ];
   ```

2. Добавить `asAwgBool`:
   `const asAwgBool = v => /^(1|true|yes|on)$/i.test(normalizeAwgValue(v));`

3. Обновить `hasAnyAwgKey()` — использовать AWG_FIELD_SPECS.some().

4. Обновить `collectAwgOptions(obj)` → `collectAwgOptions(get, rawVersion)`:
   - get = функция-геттер (для .conf: `k => iface[k]`, для JSON: `k => clientConfig[k]`)
   - Парсить все поля через AWG_FIELD_SPECS
   - Детектить hasV3, hasV31 по наличию v3/v31-полей
   - Вызвать normalizeAwgVersion с флагами
   - Вызвать buildAwgOption для фильтрации по версии

5. Добавить `normalizeAwgVersion(rawVersion, flags)`:
   - `'3.1'` → '3.1'
   - `'3'/'3.0'` → flags.hasV31 ? '3.1' : '3.0'
   - `'2'/'2.0'` → '2.0', `'1.5'` → '1.5', `'1'/'1.0'` → '1.0'
   - auto: hasV31→'3.1', hasV3→'3.0', hasV20→'2.0', hasV15→'1.5', else '1.0'

6. Добавить `buildAwgOption(parsed, version)`:
   - v3 = version.startsWith('3')
   - v3: `{version: 3}` + все поля КРОМЕ legacyOnly
   - legacy: `{}` + все поля КРОМЕ v3-only
   - Это критично: v3 device крашится если получит J1/Itime

7. Обновить `parseAmneziaAwgProxy()` (строка 834-846):
   - Был: `const { awg } = collectAwgOptions(clientConfig);`
   - Стал: `const { awg, version } = collectAwgOptions(awgLookup(clientConfig), protocolConfig.protocol_version);`
   - Добавить `proxy.awgVersion = version;`

8. Обновить `parseWireGuardConfig()` (строка 1002-1004):
   - Был: `const { awg } = collectAwgOptions(iface);`
   - Стал: `const { awg, version } = collectAwgOptions(k => getAwgKey(iface, k), '');`
   - Добавить `proxy.awgVersion = version;`

Ссылка для сравнения: `~/mihomo-antigravity/mihomo-configurator/app/parsers.js`
(апстрим parsers.js с коммитом f24241f уже склонирован).

---

### [HIGH-5] IPv6 — устранить DNS-утечки

**Файл:** `src/build.js`

**Текущее:** `ipv6: false` (строка 176) + `dns.ipv6: false` (строка 185).
Полный запрет. Если ISP раздаёт IPv6, ОС может слать AAAA-запросы
мимо TUN → утечка реального IP.

**Что менять:**
- Строка 176: `ipv6: false` → `ipv6: true`
  (mihomo ПРИНИМАЕТ IPv6-пакеты в TUN, не пропускает мимо)
- Строка 185: `dns.ipv6: false` — ОСТАВИТЬ
  (не резолвит AAAA → нет IPv6 DNS-ответов → нет утечек)
- Строка 186: `'prefer-ipv4': true` — ОСТАВИТЬ
- TUN секция (строка 206-220): добавить `'inet6-address': 'fd00::1/128'`
  (назначить fake IPv6 на TUN-интерфейс → перехватывать IPv6 трафик)
- `route-exclude-address` — IPv6 loopback/link-local уже есть, ОК.

Логика: `ipv6: true` = TUN захватывает IPv6. `dns.ipv6: false` = AAAA
не резолвятся → весь трафик IPv4 через прокси. IPv6 не утекает.

Тестировать на `browserleaks.com/ipv6` (уже в my-rules).

---

### [MEDIUM-6] Вернуть Google

**Файл:** `src/build.js`, `my-rules.yaml`

**Контекст:** Коммит `0d3e4d1` удалил proxy-group `🔎 Google`,
rule-providers `geosite-google` + `google-geoip`,
правило `OR,((RULE-SET,google-geoip),(RULE-SET,geosite-google)),🔎 Google`.
Не делать git revert — порядок правил изменился.

**Добавить заново:**

1. Proxy-group `🔎 Google` в build.js:
   ```js
   {
     name: '🔎 Google',
     type: 'select',
     hidden: true,
     icon: 'https://cdn.jsdelivr.net/gh/Koolson/Qure@master/IconSet/Color/Google_Search.png',
     proxies: ['DIRECT', '🌍 Иностранные серверы'],
     use: ['foreign_servers']
   }
   ```
   БЕЗ ru_servers (согласно решению убрать Москву).

2. Rule-providers в build.js:
   ```js
   'geosite-google': {
     behavior: 'domain', type: 'http', format: 'mrs',
     url: 'https://github.com/MetaCubeX/meta-rules-dat/raw/meta/geo/geosite/google.mrs',
     path: './rule-sets/google.mrs', interval: 86400
   },
   'google-geoip': {
     behavior: 'ipcidr', type: 'http', format: 'mrs',
     url: 'https://github.com/MetaCubeX/meta-rules-dat/raw/meta/geo/geoip/google.mrs',
     path: './rule-sets/google-geoip.mrs', interval: 86400
   }
   ```

3. Правило в rules[] — ПОСЛЕ AI-правила (строка 649), ДО ru-blocked:
   `'OR,((RULE-SET,google-geoip),(RULE-SET,geosite-google)),🔎 Google'`

   Порядок важен: Google Gemini матчится AI-правилом раньше (строка 649).
   Остальной Google → `🔎 Google` → DIRECT по умолчанию.

4. Убрать `GEOSITE,google-play` из `my-rules.yaml` строка 85
   (покроется geosite-google).

Google по умолчанию DIRECT. Юзер может переключить на foreign
через custom.yaml (hidden: false + proxies override).

---

### [MEDIUM-7] Добавить legiz ru-bundle + rknasnblock

**Файл:** `src/build.js`

**Контекст:** У нас `ru-blocked` от shvchk — ручная курация
заблокированных сайтов. legiz `ru-bundle` — агрегат из itdoginfo +
no-russia-hosts + antifilter-community + rknasnblock. Более полный список.
Не заменяем shvchk, ДОПОЛНЯЕМ.

re-filter НЕ добавляем — пересекается с ru-bundle, избыточен.

**Добавить в rule-providers:**
```js
'ru-bundle': {
  type: 'http', behavior: 'domain', format: 'mrs',
  url: 'https://github.com/legiz-ru/mihomo-rule-sets/raw/main/ru-bundle/rule.mrs',
  path: './ru-bundle/rule.mrs', interval: 86400
},
'rknasnblock': {
  type: 'http', behavior: 'ipcidr', format: 'mrs',
  url: 'https://github.com/legiz-ru/mihomo-rule-sets/raw/main/ru-bundle/rknasnblock.mrs',
  path: './ru-bundle/rknasnblock.mrs', interval: 86400
}
```

**Добавить в rules[] — рядом с `RULE-SET,ru-blocked`:**
```
'RULE-SET,ru-bundle,🚫 Заблокированные сайты (RU)',
'RULE-SET,rknasnblock,🚫 Заблокированные сайты (RU)',
```

---

### [MEDIUM-8] GitLab CI/CD — rsync двух файлов

**Файл:** `.gitlab-ci.yml` (создать в корне проекта)

**Решение:** rsync ТОЛЬКО `src/build.js` и `src/parsers.js` на сервер,
затем запуск buildvpn. Данные юзеров (data/, out_keys/, public/) НЕ трогаются.
git pull НЕ используем — может затереть ключи юзеров в проде.

```yaml
stages:
  - deploy

deploy:
  stage: deploy
  only:
    - master
  before_script:
    - eval $(ssh-agent -s)
    - echo "$DEPLOY_SSH_KEY" | tr -d '\r' | ssh-add -
    - mkdir -p ~/.ssh && chmod 700 ~/.ssh
    - ssh-keyscan -p $DEPLOY_PORT $DEPLOY_HOST >> ~/.ssh/known_hosts
  script:
    - rsync -avz -e "ssh -p $DEPLOY_PORT"
        src/build.js src/parsers.js
        $DEPLOY_USER@$DEPLOY_HOST:/opt/subscription-manager/src/
    - ssh -p $DEPLOY_PORT $DEPLOY_USER@$DEPLOY_HOST
        "cd /opt/subscription-manager && BASE_URL=https://sub.k3k.lol node src/build.js"
```

Variables в GitLab CI/CD Settings → Variables:
- `DEPLOY_SSH_KEY` (type: File) — приватный SSH-ключ
- `DEPLOY_HOST` — IP или домен сервера
- `DEPLOY_PORT` — SSH порт (обычно 22)
- `DEPLOY_USER` — юзер на сервере (deploy-bot или основной)

---

### [MEDIUM-9] AWG 3.0 генерация юзеров — SCP wrapper

Требует ручного участия на VPN-сервере. Цель: перехватить SCP-команды
AmneziaVPN GUI чтобы понять что именно AWG 3.0 заливает на сервер.

**Инструкция:**

1. На VPN-сервере создать wrapper `/usr/local/bin/scp-logger.sh`:
   ```bash
   #!/bin/bash
   LOG_DIR="$HOME/awg-scp-log"
   mkdir -p "$LOG_DIR"
   TS=$(date +%Y%m%d_%H%M%S)
   echo "$(date) CMD: $SSH_ORIGINAL_COMMAND" >> "$LOG_DIR/$TS.log"
   if [[ "$SSH_ORIGINAL_COMMAND" == scp* ]]; then
     tee "$LOG_DIR/$TS.data" | eval "$SSH_ORIGINAL_COMMAND"
   else
     eval "$SSH_ORIGINAL_COMMAND" 2>&1 | tee "$LOG_DIR/$TS.out"
   fi
   ```
   `chmod +x /usr/local/bin/scp-logger.sh`

2. В `~/.ssh/authorized_keys` для ключа AmneziaVPN добавить forced command:
   ```
   command="/usr/local/bin/scp-logger.sh" ssh-rsa AAAA... amnezia-vpn
   ```

3. Запустить AmneziaVPN GUI → подключиться к серверу → создать юзера.
   Все SCP-операции сохранятся в `~/awg-scp-log/`.

4. Также запустить `amnezia-vpn --cli` для перехвата основных SSH-команд.

5. На основе логов обновить `gen.sh`:
   - Добавить флаг `--awg-version 3`
   - Генерировать HeaderProtectionKey и другие v3-поля
   - Использовать `awg3` вместо `awg` если нужно

---

### [DEFERRED] Десктопные RU-приложения (PROCESS-NAME для Windows/Linux)

Отложено. Не критичная дыра: по IP-листам и доменам (`GEOIP,RU,DIRECT`,
`DOMAIN-SUFFIX,ru,DIRECT`) трафик RU-приложений и так идёт напрямую.
Яндекс.Браузер теоретически может логгировать IP прокси, но при текущей
маршрутизации большая часть его трафика не попадёт в прокси.

Когда вернёмся: legiz `ru-app-list.yaml` содержит только Android package
names (`com.yandex.browser` и т.п.). Для десктопа нужен отдельный
rule-provider с `PROCESS-NAME` для Windows/Linux/macOS exe
(browser.exe, YandexBrowser.exe, mailru.exe и т.д.).
Готового списка не найдено — нужно составлять вручную или regex:
`PROCESS-NAME-REGEX,(?i).*yandex.*,DIRECT` и аналогично.

---

---

## 2026-10-16 — Реализовано: DNS дедлок-фри, порядок правил, стек mips и схема тестирования

- [x] **Устранение DNS-дедлока и DoH routing:**
  - `nameserver` использует прямые IP (`1.1.1.1`, `8.8.8.8`) с принудительной маршрутизацией в прокси: `#🌍 Иностранные серверы`.
  - Добавлен `proxy-server-nameserver` с российскими DoH/DoT (`common.dot.dns.yandex.net`, `tls://77.88.8.8`).
  - `default-nameserver` очищен от hostname-based DoH, оставлены надежные IP (`77.88.8.8`, `94.140.14.140`).
  - Включен `cache-algorithm: arc` и `respect-rules: true`, удален невалидный `prefer-ipv4`.
- [x] **Починка rule-providers:**
  - `ru-blocked` переведен в `behavior: domain, format: text, path: ./rule-sets/ru-blocked.txt`.
  - `geosite-tiktok` переведен в бинарный `format: mrs`.
  - Удален inline-провайдер `quic` и правило `- RULE-SET,quic,REJECT-DROP` (разблокирован QUIC / HTTP/3).
  - В `sniffer.sniff` добавлен перехват `QUIC` (443, 8443).
- [x] **Оптимизация правил и no-resolve:**
  - `RULE-SET,my-rules` поднят на 2-ю позицию для мгновенного ручного переопределения.
  - `ru-bundle` и `ru-blocked` установлены **выше** `DOMAIN-SUFFIX,ru,DIRECT`.
  - `DOMAIN-SUFFIX,xn--p1ai,DIRECT` вместо кириллицы `.рф`.
  - Очищены ключевые слова AI (`grok.com`, `x.ai`, `copilot.microsoft.com`).
  - `geosite-meta` перенесен в `👥 Facebook`.
  - Все IP-правила (`discord_voiceips`, `telegram-ips`, `facebook-ips`, `IP-ASN,32934`, `google-geoip`, `GEOIP,RU`, `rknasnblock`) перенесены в конец перед `MATCH` строго с флагом `no-resolve`.
- [x] **Отказ от явного указания `tun.stack` и IPv6 Blackhole через TUN:**
  - `stack` не указывается в конфиге: новые клиенты (v1.19.32+) автоматически используют свой дефолт `mips`, а старые клиенты (до v1.19.31) — дефолт `gvisor`, что предотвращает ошибки парсинга при обновлении.
  - В корне `ipv6: true`, в `dns` `ipv6: false`, в `tun` добавлен `inet6-address: [fdfe:dcba:9876::1/126]`, первым правилом стоит `IP-CIDR6,::/0,REJECT-DROP,no-resolve`.
- [x] **Балансировка `sticky-sessions`:**
  - Добавлена группа `⚖️ Балансировка (Иностранные)` (тип `load-balance`, стратегия `sticky-sessions`) в `proxy-groups`.
- [x] **Схема безопасного тестирования (buildvpn test / revert / promote):**
  - Поддержка аргументов `test`, `revert`, `promote` через состояние в `data/.build-mode.json`.
  - Для тестера (`Me`) генерируются параллельно `${token}` (тестовый конфиг) и `${token}_stable` (стабильный резерв) без клонирования папок в `data/`.
  - Все обычные пользователи получают проверенный стабильный конфиг.

### [CRITICAL-1] Версионирование и отслеживание ключей в Git
- **Проблема:** Ключи пользователей (`data/` и `out_keys/`) не версионируются в репозитории (в `.gitignore`). При случайной перезаписи имени файла или сбое скрипта `sub.sh`/`sub_vless.sh` конфиг перетирается.
- **Задача:**
  - Создать локальный/приватный git-репозиторий для `data/` и `out_keys/` на сервере (или шифрование через `git-crypt` / `age`).
  - Логировать каждый релиз ключей отдельным коммитом с датой и именем сервера/юзера, чтобы иметь мгновенный `git checkout` / `git diff`.
  - **Безопасность:** Запрет ассистентам/агентам на вывод в контекст приватных ключей, паролей и токенов пользователей (правило AGENTS.md).

---

### [PERF-2] Ограничения iOS Network Extension (~50 МБ RAM)
- **Проблема:** На iOS (Shadowrocket, Loon, Stash, Sing-box) туннель работает внутри системного Network Extension с жёстким лимитом памяти около 50 МБ. При превышении iOS молча прибивает процесс. Тяжёлые списки правил вызывают краши на слабых iPhone.
- **Задачи по облегчению конфига:**
  1. **`oisd_small` вместо `oisd_big`:** Заменить огромный OISD Big на лёгкий OISD Small (или сделать опцией через `custom.yaml`).
  2. **Убрать `IP-ASN`:** `IP-ASN,32934` заставляет ядро Mihomo держать в памяти отдельную ASN-базу (~15-20 МБ). Заменить на лёгкий `ipcidr`-рулсет в формате `.mrs`.
  3. **`rule-set:` вместо `geosite:` в `nameserver-policy`:** В `buildDns()` строка `'geosite:category-ru'` загружает монолитный файл `GeoSite.dat` в память. Переписать на `rule-set:geosite-ru` (используя уже скачанный компилированный `.mrs`).
  4. **Перевести classical YAML списки в `.mrs`:** Все rule-providers перевести из текстового `yaml` в скомпилированный бинарный `format: mrs`.
  5. Помнить: `PROCESS-NAME` правила на iOS мертвы (iOS не отдаёт имя процесса туннелю), но безвредны на десктопе.

---

### [PERF-3] DNS: DoH vs plain UDP и принудительный резолв в fake-ip
- **Задачи:**
  1. **DoH в `direct-nameserver`:** Mihomo опрашивает DNS-серверы параллельно и берёт первый пришедший ответ. При смеси DoH и plain UDP (77.88.8.8) почти всегда побеждает plain UDP по 53 порту, нивелируя шифрование. Для строгого fail-closed режима оставить только `https://` и `tls://` резолверы.
  2. **`respect-rules: true`:** Проверить и включить `respect-rules: true` в секции `dns`, чтобы собственные DoH-запросы Mihomo к зарубежным апстримам шли по правилам маршрутизации, а не уходили с прямого RU IP.
  3. **Проверить `prefer-ipv4`:** Проверить по коду Mihomo актуальность ключа `prefer-ipv4` в секции `dns` (при `ipv6: false` глобально он может быть избыточным).

---

### [PERF-4] Оптимизация порядка правил и снижение нагрузки на CPU
- **Задачи:**
  1. **`no-resolve` на IP-правилах:** В режиме `fake-ip` любое правило по IP (`IP-CIDR`, `GEOIP,RU`) без флага `no-resolve` вынуждает ядро мгновенно слать реальный DNS-запрос. Добавить `no-resolve` ко всем вспомогательным IP-правилам, где домен уже известен.
  2. **Punycode для `.рф`:** Добавить `DOMAIN-SUFFIX,xn--p1ai,DIRECT` рядом с `DOMAIN-SUFFIX,рф,DIRECT`, так как в сетевых пакетах SNI и DNS домены приходят в Punycode кодировке.
  3. **Проверить формат `ru-blocked`:** Проверить `ru-blocked` от shvchk: если источник содержит плоский список `+.domain.com`, то при `behavior: classical, format: yaml` парсер падает с ошибкой. Исправить на `behavior: domain, format: text`.
  4. **Нагрузка от `PROCESS-NAME`:** Поиск процесса на каждое новое соединение опрашивает netlink и сканирует `/proc/*/fd` на Linux. На серверах/роутерах выносить процессные правила в конец списка или отключать `find-process-mode: off`.

---

---

## Бэклог и нерешённые проблемы (для будущих сессий)

### [TODO-1] AmneziaWG / WireGuard: Конфликт «1 ключ — 1 устройство»
- **Проблема:** У протокола WireGuard/AWG связка `(PublicKey, AllowedIPs)` на сервере уникальна. Если один и тот же `.conf` импортирован на телефон и ноутбук одного пользователя, при одновременной работе они постоянно перебивают endpoint друг друга на сервере (сессии флапают, пакеты теряются).
- **Варианты решения:**
  1. Генерировать саб-профили ключей на пользователя: `Me_mobile.conf`, `Me_pc.conf` с уникальными внутренними IP (`10.8.0.x`).
  2. Переводить многодевайсных пользователей на Hysteria2 и VLESS, которые по своей природе поддерживают параллельные сессии с одного аккаунта без коллизий.

### [TODO-2] YouTube: Балансировка и защита от иностранной рекламы (RU -> EU)
- **Контекст:** Пользователи хотят смотреть YouTube через российские серверы (где нет рекламы), но иметь автоматический уход на европейские ноды, если российский сервер заблокирован или перегружен.
- **Нюанс:** Если использовать `load-balance` в группе YouTube, половина трафика пойдет в EU, и юзер снова увидит зарубежную рекламу.
- **Текущее решение:** Селектор `▶️ YouTube` завязан на `♻️ Резерв (RU -> EU)` (`fallback` с приоритетом `ru_servers` -> `foreign_servers`).
- **На будущее:** Исследовать связку `url-test` с большим `tolerance` или двухуровневый fallback: `fallback[ load-balance(RU), load-balance(EU) ]`.

### [TODO-3] Диагностика недоступности AWG 3.1 на отдельных локациях
- **Симптом:** На одной VPS-локации AWG 3.1 работает стабильно, а на другой не проходит health-check (при этом Hysteria2 на обеих локациях работает идеально).
- **Задачи:**
  1. Проверить, не глушит ли ТСПУ конкретные UDP-порты WireGuard/AWG на проблемном IP.
  2. Проверить разницу в проверках: Quickshell плагин пингует через свой сервис/endpoint, а Mihomo проверяет через `https://www.gstatic.com/generate_204`. Протестировать задержку вручную через Mihomo API: `GET /proxies/<name>/delay?url=https://www.gstatic.com/generate_204&timeout=5000`.

### [TODO-4] Двухуровневая группа: Fallback [ Load-Balance(Hy2 + AWG), VLESS ]
- **Идея:** В группе `🌍 Иностранные серверы` сделать каскад:
  1. Первым приоритетом — балансировщик скоростных UDP-протоколов (`load-balance` только между Hysteria2 и AWG).
  2. Вторым приоритетом (резерв) — группа `VLESS Reality TCP`, которая включается автоматически только в том случае, если провайдер полностью заглушил UDP-трафик.

### [TODO-5] AmneziaWG 3.1: Перенос из Docker на чистый хост (Baremetal)
- **Контекст:** Сейчас AWG на некоторых VPS крутится внутри Docker-контейнера.
- **Задача:** Развернуть AWG 3.1 напрямую на хост-системе VPS через нативный интерфейс и iptables/nftables. Это устранит оверхед сетевого моста Docker и исключит скрытые потери UDP-пакетов при высокой нагрузке.

### [TODO-6] Telegram-бот и WebApp для выдачи подписок и профилей
- **Контекст:** Раздача ссылок пользователям вручную через SSH/терминал требует времени, а пользователям с iOS и Android нужны разные профили.
- **Задача:** Разработать Telegram-бота с WebApp (Node.js/Python), который:
  1. Генерирует пользователя и криптографический токен по команде админа или инвайту.
  2. **Детект платформы / iOS профиль:** пользователям с iOS автоматически выдавать ссылку на облегчённый конфиг с `oisd_small` (для удержания в 50 МБ лимите памяти Network Extension) и без лишних правил.
  3. **Telegram WebApp:** дать возможность продвинутым пользователям переключать опции своего профиля через мини-приложение (например, включить `oisd_big` для Android/ПК при желании, вкл/выкл определенные селекторы, посмотреть статус нод).

### [TODO-7] Ревизия `my-rules.yaml` по приватности
- **Задача:** Провести ревизию правил в `my-rules.yaml`.
  1. [x] Удалены тестовые чекеры (`browserleaks.com`, `dnsleaktest.com`), а общие IP/гео-детекторы вынесены в `ip-geo-detect` (`category-ip-geo-detect.mrs`) и `my-rules-direct.yaml` (2026-12-17).
  2. [ ] Перевести классические правила в формат `.mrs`, где это возможно, для оптимизации скорости матчинга.

### [TODO-8] Десктопная изоляция Яндекс.Браузера и шпионского ПО (Windows/Mac/Linux)
- **Контекст:** На Android приложения блокируются нативно через `tun.exclude-package`. На ПК нужен точечный перехват исполняемых файлов.
- **Задача:** Добавить в `my-rules.yaml` процессные правила (`PROCESS-NAME,browser.exe,DIRECT`, `PROCESS-NAME,yandex.exe,DIRECT`), чтобы браузер не имел доступа в туннель.

### [FEATURE-9] Поддержка Web-интерфейса Zashboard в custom.yaml
- **Контекст:** Управление ядром Mihomo через веб-интерфейс Zashboard без использования тяжелых сторонних GUI.
- **Строки для добавления в `data/<user>/custom.yaml`:**
  ```yaml
  external-controller: 127.0.0.1:<СГЕНЕРИРОВАННЫЙ_СЛУЧАЙНЫЙ_ПОРТ>
  external-ui: ./ui
  external-ui-url: https://github.com/Zephyruso/zashboard/releases/latest/download/dist-cdn-fonts.zip
  secret: "<СЕКРЕТ_ИЛИ_ПАРОЛЬ_ПОЛЬЗОВАТЕЛЯ>"
  ```
- **Задача:** Добавить автоматическую генерацию этих 4-х параметров в `build.js` / Telegram-бот по флагу пользователя (или через команду `/zashboard on`).

### [TODO-10] Разделение UDP и TCP нод через Sub-rules (выключение QUIC для VLESS)
- **Идея:** Через механизм `sub-rule` в Mihomo отключать QUIC (UDP 443) для VLESS Reality TCP (или заворачивать QUIC только в Hysteria 2 / AWG), чтобы предотвратить зависания и потерю UDP-пакетов при пересылке QUIC через TCP.

### [TODO-11] Идентификация устройств (HWID) и мульти-выдача AWG
- **Идея:** Для полного решения ограничения «1 ключ AWG = 1 устройство» исследовать передачу идентификатора устройства (HWID / кастомный заголовок или путь `/configs/<token>/<device>`) в запросах подписки. При запросе с нового устройства выдавать отдельный слот/конфиг из пула AWG.

### [TODO-12] Удаленное управление клиентом через Reverse-туннель (Zashboard REST API)
- **Идея:** Организация обратного туннеля от клиента к серверу (через SSH remote port forwarding, Tailscale или WebSocket reverse-proxy) для порта `external-controller` (Zashboard). Это позволит серверу подписок отправлять REST API команды прямо в ядро Mihomo пользователя в режиме реального времени.

### [TODO-13] Шифрование провайдеров через Age (age-secret-key)
- **Контекст:** В Mihomo v1.19.0+ появилась встроенная поддержка `age-secret-key` в `proxy-providers`.
- **Подтвержденные тесты:** Протестировано на бинарнике Mihomo Meta v1.19.33: если в мастер-конфиге прописан `age-secret-key: AGE-SECRET-KEY-...`, а файл провайдера на сервере временно отдан **без шифрования (обычный YAML)** — ядро Mihomo НЕ ломается и парсит YAML штатно! Если файл зашифрован — ядро автоматически расшифровывает ASCII Armor в RAM.
- **Двухэтапный план безопасного внедрения (Rollout Blueprint):**
  1. **Этап 1 (Раздача ключей без шифрования):**
     - В `src/build.js` генерировать `age.key` для каждого юзера (`mihomo age keygen` -> сохранять в `data/<user>/age.key` с правами 0600).
     - В `httpProxyProvider` добавить `provider['age-secret-key'] = ageSecretKey`.
     - Файлы `public/providers/${token}_foreign.yaml` и `_ru.yaml` оставлять **чистым YAML**, параллельно сохранять локальные бэкапы `${token}_foreign.yaml.bak`.
     - Все клиенты Mihomo v1.19+ при обновлении заберут ключ себе в локальный конфиг.
  2. **Этап 2 (Включение шифрования через 7–14 дней):**
     - Запустить шифрование: `mihomo age encrypt <pubkey> <source.yaml> <target.yaml>`.
     - Файл на веб-сервере превращается в `-----BEGIN AGE ENCRYPTED FILE-----`.
     - Обычный пользователь или парсер без ключа видит зашифрованную кашу, а клиент расшифровывает на лету.
- **Где менять код:**
  - `src/build.js`: функция `httpProxyProvider` (добавление `age-secret-key`), `getOrCreateAgeKey(userDir)`, вызов `mihomo age encrypt`.
  - Резервные копии: всегда держать `.bak` файлы незашифрованными на сервере.

### [TODO-14] Подмена имени профиля на уровне Angie для устаревших клиентов
- **Задача:** Пользователи на старых версиях клиентов (до Mihomo 1.19 / старые Clash Verge) не получают новые фичи. Чтобы не ломать им VPN блоком `reject`, отдавать им конфиг с именем профиля `⚠️ ОБНОВИТЕ ПРИЛОЖЕНИЕ`.
- **Реализация в конфиге Angie (`/etc/angie/http.d/sub.conf`):**
  ```nginx
  map $http_user_agent $is_legacy_clash {
      default 0;
      ~*clash\.meta/(v?1\.(1[0-8]|[0-9])\.) 1;
      ~*clash-verge/(v?1\.[0-3]\.) 1;
      ~*flclash/(v?0\.[0-7]\.) 1;
      ~*clash/ 1;
  }

  map $http_user_agent $sub_name {
      default "k3k.lol VPN";
      ~*clash\.meta/(v?1\.(1[0-8]|[0-9])\.) "⚠️ ОБНОВИТЕ ПРИЛОЖЕНИЕ";
      ~*clash-verge/(v?1\.[0-3]\.) "⚠️ ОБНОВИТЕ ПРИЛОЖЕНИЕ";
      ~*flclash/(v?0\.[0-7]\.) "⚠️ ОБНОВИТЕ ПРИЛОЖЕНИЕ";
      ~*clash/ "⚠️ ОБНОВИТЕ ПРИЛОЖЕНИЕ";
  }

  location ~ ^/configs/ {
      root /opt/subscription-manager/public;
      add_header Content-Disposition "attachment; filename=\"$sub_name\"" always;
      add_header Profile-Title "$sub_name" always;

      # Для клиентов v1.14+, читающих profile-name внутри YAML:
      sub_filter_types text/yaml text/plain application/x-yaml;
      sub_filter 'profile-name: "Subscription Manager"' 'profile-name: "$sub_name"';
      sub_filter_once on;
  }
  ```

### [TODO-15] Селектор «🇷🇺 Российский трафик» для доступа к сервисам РФ из-за рубежа
- **Контекст:** Сейчас российский трафик (`.ru`, `.su`, `.xn--p1ai`, `GEOIP,RU`) безусловно идет в `DIRECT`. Это идеально внутри РФ, но если пользователь выезжает за границу (отпуск, релокация, командировка), у него перестают открываться российские банки, Госуслуги, Кинопоиск и госсайты из-за географических блокировок со стороны РФ.
- **Реализация селектора:**
  - Создан селектор `🇷🇺 Российский трафик` (по умолчанию `hidden: true`):
    ```yaml
    - name: '🇷🇺 Российский трафик'
      type: select
      hidden: true
      icon: 'https://cdn.jsdelivr.net/gh/Koolson/Qure@master/IconSet/Color/Russia.png'
      proxies:
        - 'Без VPN (напрямую)'   # DIRECT (активен по умолчанию)
        - '🇷🇺 Российские серверы' # Направляет трафик через сервер в РФ
    ```
  - В `rules`:
    Вместо жесткого `DIRECT` для зоны РФ трафик направлен в селектор:
    ```yaml
    DOMAIN-SUFFIX,ru,🇷🇺 Российский трафик
    DOMAIN-SUFFIX,xn--p1ai,🇷🇺 Российский трафик
    DOMAIN-SUFFIX,su,🇷🇺 Российский трафик
    GEOIP,RU,🇷🇺 Российский трафик
    ```
- **Результат для пользователя:**
  - Находясь в России: селектор скрыт (`hidden: true`), активен дефолтный пункт `Без VPN (напрямую)`, российский трафик идет напрямую в обход VPN с максимальной скоростью домашнего провайдера.
  - При поездке за границу: через `custom.yaml` (или в интерфейсе) активируется переключатель на `🇷🇺 Российские серверы` — и все российские ресурсы открываются через российский VPS без необходимости ставить отдельный VPN.

### [PERF-10] Маршрутизация QUIC (UDP 443/8443) в связке 10G (AWG/Hy2) и 500M (VLESS)
- **Контекст:** На 10G сервере живут ядерный AWG 3.1 (`kmod`) и Hysteria 2 (родной быстрый UDP). На 500M сервере живёт VLESS Reality (TCP). В общей балансировке 2/3 уходит на 10G, 1/3 — на VLESS.
- **Проблема:** Заворачивание QUIC (UDP 443) в TCP-туннель VLESS вызывает TCP Meltdown (двойной контроль перегрузки), дропы и фризы видео. При блокировке QUIC на VLESS браузер за 10 мс переключается на быстрый HTTP/2 over TCP. Но на 10G нодах QUIC резать нельзя — там он работает нативно и быстро.
- **Подвох конвейера Mihomo:** Ядро при проходе правил видит только тип пакета (`NETWORK,udp`, `DST-PORT,443`), но ещё НЕ знает, какую именно ноду выберет балансировщик. Напрямую написать «если выбран VLESS, сделать REJECT» невозможно.
- **Варианты реализации (выбрать при внедрении):**
  - **Способ 1 (через SUB-RULE + exclude-filter):**
    Создаётся отдельная группа только с 10G UDP-нодами без VLESS:
    ```yaml
    proxy-groups:
      - name: ⚡ Только UDP-ноды (10G)
        type: load-balance
        strategy: sticky-sessions
        hidden: true
        lazy: true
        url: https://www.gstatic.com/generate_204
        interval: 300
        use:
          - foreign_servers
        exclude-filter: "(?i)vless"

    sub-rules:
      no-quic-on-vless:
        - AND,((NETWORK,udp),( OR,((DST-PORT,443),(DST-PORT,8443)) )),⚡ Только UDP-ноды (10G)
        - MATCH,🌍 Иностранные серверы

    rules:
      - SUB-RULE,(RULE-SET,geosite-youtube),no-quic-on-vless
      - SUB-RULE,(RULE-SET,geosite-google),no-quic-on-vless
    ```
    *Результат:* VLESS получает 0% QUIC-трафика (только чистый TCP). Весь QUIC уходит на 10G сервер (AWG + Hy2).
  - **Способ 2 (нативный Priority через `udp: false` на VLESS):**
    В `src/parsers.js` при парсинге VLESS выставлять `udp: false`. Согласно доке Mihomo (Priority), если пакет UDP, а нода не поддерживает UDP, ядро спускает пакет вниз по списку правил до `REJECT-DROP`.
    *Минус:* если 10G ноды упадут, на VLESS перестанут работать голосовые звонки и игры по UDP.
  - **Способ 3 (каскадный гибрид):**
    Проверка здоровья 10G группы через SUB-RULE. Если 10G живы — QUIC идёт в `⚡ Только UDP-ноды (10G)`. Если упали — QUIC реджектится, принудительно переводя браузер на TCP через VLESS.

### [PERF-11] Замена ручной подсети Fastly на .mrs и интеграция Amazon AWS
- **Fastly:** Заменить хардкод `IP-CIDR,151.101.0.0/16` на официальный динамический `.mrs` rule-set:
  - `url: https://github.com/MetaCubeX/meta-rules-dat/raw/meta/geo/geoip/fastly.mrs`
  - `path: ./rule-sets/fastly-ips.mrs`
  - Правило: `- RULE-SET,fastly-ips,🚫 Заблокированные сайты (RU),no-resolve`
- **Amazon AWS (подсети EC2, CloudFront, Global Accelerator):**
  - Подсеть AWS блокируется ТСПУ (ломает лобби PUBG, авторизацию в сервисах и т.д.).
  - Источник `.mrs`: `https://github.com/PentiumB/CDN-RuleSet/releases/latest/download/amazon.mrs` (репозиторий от PentiumB, на который ссылается legiz).
  - Варианты добавления:
    - *Вариант A:* Добавить `amazon-ips.mrs` строго для TCP: `AND,((NETWORK,tcp),(RULE-SET,amazon-ips)),🌍 Зарубежный сервер` выше `games-direct`.
    - *Вариант B:* Вынести заблокированные домены игр (`pubg.com`, `playbattlegrounds.com`, `krafton.com`) в `my-rules` или репортить авторам `ru-bundle`.

### [DIAG-12] Порядок `games-direct` и дебаг прохождения правил
- **Контекст проблемы с PUBG:**
  - В логах видно: `[TCP] dial 🎮 Игры (DIRECT) (match RuleSet/games-direct) TslGame.exe --> zk-ga-pcprod-b2a1cc0c.acs.pubg.com:40002 error: dial tcp 52.223.3.243:40002: i/o timeout`.
  - Так как `games-direct` стоит выше доменных блокировок, весь трафик `TslGame.exe` и `ExecPubg.exe` улетает в `DIRECT`. Лобби и античит на заблокированных IP AWS не открываются.
- **Дебаг маршрутизации (как отслеживать в логах ядра):**
  - Mihomo пишет точный лог совпадения: `[TCP/UDP] dial <ГРУППА> (match <ТИП_ПРАВИЛА>/<ИМЯ>) <IP_КЛИЕНТА> --> <ЦЕЛЬ>`.
  - Если запрос перехвачен не той группой — смотреть первое совпавшее правило выше по списку.
- **Варианты решения для игр:**
  - Подвинуть `games-direct` ниже доменных списков блокировок (`ru-bundle`, `ru-blocked`).
  - Либо ограничить `games-direct` на уровне правила или репозитория legiz: перехватывать только UDP для PUBG, пропуская TCP-авторизацию к общим правилам проксирования.

### [PERF-13] Позиционирование `GEOIP,RU` vs `rknasnblock` vs отказ от `GeoIP.dat` [ВЫПОЛНЕНО 2026-11-09]
- [x] Полный отказ от `GeoIP.dat` и `GeoSite.dat`:
  - `dns.nameserver-policy`: `geosite:category-ru` заменен на `rule-set:geosite-ru` (`category-ru.mrs`).
  - `rules`: `GEOIP,RU` заменен на `RULE-SET,geoip-ru` (`ru.mrs`).
  - `RULE-SET,rknasnblock` позиционирован строго выше `RULE-SET,geoip-ru`, оба в конце списка без no-resolve.

### [PERF-16] Игры, защита от блокировок РКН и предотвращение ложного DNS-резолва (баг #1798)
- **Контекст:** При использовании составных правил `AND` с IP-правилами без `no-resolve` ядро Mihomo (issue #1798) может инициировать DNS-резолв для доменных соединений уже на 12-й строчке правил.
- **Решение:**
  - В правиле для игр зафиксирован `no-resolve`:
    `AND,((RULE-SET,games-direct),(RULE-SET,rknasnblock,no-resolve)),🌍 Зарубежный сервер`
  - Доменные соединения не инициируют ранний DNS-резолв.
  - Сырые игровые UDP/TCP соединения, попадающие под заблокированные диапазоны, перенаправляются в VPN.
  - Проверить debug-логом (`log-level: debug`), что `youtube.com` и другие домены не резолвятся раньше времени.
  - Не выносить лобби игр в VPN принудительно, пока по логам Connections в Zashboard не подтвердится отвал конкретного домена.

### [ARCH-17] Мультидевайс для WireGuard / AWG (архитектура без коллизий)
- **Суть проблемы:** У WireGuard один ключ — это один peer с одним endpoint. Сервер запоминает сокет, откуда пришел последний пакет. Если 2 устройства делят один ключ, они перехватывают endpoint друг у друга и отваливаются. Раздавать ключи по кругу, по User-Agent или IP-хешу нельзя (UA у ядра одинаковый, IP меняется).
- **Целевая схема:**
  - 1 устройство = 1 ключ = 1 peer со своим `/32` на VPS = 1 статическая ссылка с отдельным токеном устройства.
  - Переписать скрипты развертывания AWG (`gen.sh`, `sub.sh`), чтобы генерировать пул из 5-10 готовых пиров на пользователя.
  - Раздача статических конфигов через Nginx под каждое устройство без сложной логики на бэкенде.

### [HY2-19] Плавная миграция Hysteria 2 на раздельные ключи пользователей
- **Контекст:** Сейчас все пользователи делят один общий пароль Hysteria 2. Требуется бесшовно перевести пользователей на индивидуальные пароли без отвала сервиса.
- **План миграции (двухэтапный):**
  1. *Этап 1 (Параллельная поддержка):* Hysteria 2 поддерживает мульти-пользовательскую аутентификацию (через `auth.type: userpass` со списком учетных записей или `auth.type: command`). В конфиг сервера `config.yaml` Hysteria 2 добавляются индивидуальные токены пользователей параллельно с сохранением текущего общего пароля. Скрипт генерации (`gen_hy2.sh` / `sub_hy2.sh`) обновляет клиентские конфиги на персональные пароли.
  2. *Этап 2 (Вывод общего ключа):* Спустя несколько дней (когда все клиенты обновят подписку и перейдут на персональные пароли), общий пароль удаляется из конфигурации сервера.

### [AWG-20] Рандомизация маскировки AmneziaWG (профили и сигнатуры I1-I5)
- **Контекст:** Сейчас ноды используют фиксированные параметры обфускации.
- **Анализ рандомизации (Critical vs Non-Critical):**
  - *Критические параметры (должны строго совпадать на сервере и у клиента):* `Port`, `S1`, `S2`, `S3`, `S4`, `H1`-`H4`, `HeaderProtectionKey`, `RandomTrailers`. Их нельзя менять «на лету» для клиента без перезапуска интерфейса на VPS.
  - *Не-критические параметры (Mimicry looks & signature packets):* Сигнатурные пакеты первого рукопожатия `I1`-`I5` (Look: DNS на 53, QUIC на 443, STUN, WebRTC, SIP, NTP, SSDP), а также `Jc`, `Jmin`, `Jmax`. Сервер их игнорирует, а клиент отправляет перед хэндшейком для обмана эвристики DPI.
- **План внедрения:**
  - Генерировать разные наборы сигнатурных пакетов (`I1`-`I5`) под порт ноды (DNS для 53, QUIC для 443, STUN/DTLS для нестандартных портов).
  - Подмешивать уникальный `Signature seed` на устройство в `gen.sh`, чтобы хэндшейк каждого клиента выглядел уникально для ТСПУ без поломки совместимости с сервером.

### [ARCH-14] Мультидевайс для WireGuard / AWG (без привязки к `x-hwid`)
- **Проблема:** У WireGuard/AWG связка `(PublicKey, AllowedIPs)` уникальна. При одновременной работе 2 устройств на одном ключе начинаются коллизии и потеря пакетов. Раздавать ключи «по кругу при каждом запросе» нельзя: фоновые обновления (`interval: 3600`) за пару часов перетрут слоты и отзовут ключи спящих устройств.
- **Нюанс с `x-hwid`:** Заголовок `x-hwid` отправляют только некоторые клиенты (FlClash, Mihomo Party, Stash). Большинство сторонних клиентов его не шлют.
- **Варианты архитектуры (на выбор):**
  - *Вариант A (Суб-профили / ручные ссылки):* Выдавать юзеру персональные ссылки под разные устройства: `${token}_pc` и `${token}_phone`. Единый источник ключей, но разные слоты пиров.
  - *Вариант B (Комбинированный фингерпринт):* При запросе `/configs/<TOKEN>` определять устройство по связке: `User-Agent` + тип платформы + IP подсети клиента. Фиксировать слот на 30 дней.
  - *Вариант C (Разделение протоколов):* Оставить AWG для стационарных/одиночных подключений, а мультидевайсных пользователей переводить на Hysteria 2 и VLESS Reality, которые нативно поддерживают неограниченное число параллельных сессий с одного аккаунта без коллизий.

### [SEC-15] Безопасный HTTP-листенер и отлов утечек токенов (порт 80 в Angie)
- **Проблема:** Если юзер по ошибке кликнет `http://sub.domain/configs/<TOKEN>`, ссылка с токеном передаётся в открытом виде по сети. Обычный 301-редирект подтверждает наличие пути, а токен уже скомпрометирован в открытом канале.
- **Решение:**
  - На порту 80 перехватывать запросы к `^/(configs|providers)/` и отдавать `return 444` (мгновенный сброс TCP без ответа) с записью в отдельный лог `http_token_leaks.log`.
  - Обязательно сохранять `proxy_pass http://127.0.0.1:8080;` для `location ^~ /.well-known/acme-challenge/`, чтобы не ломался выпуск/продление сертификатов Let's Encrypt в Angie.
  - Все остальные обычные запросы (корень) редиректить `301 https://$host$request_uri`.

### [ANDROID-CMFA] Ограничения Clash Meta for Android (`allowBypass`, `allowIpv6`, `tun`)
- **Проверено по исходникам `MetaCubeX/ClashMetaForAndroid`** (`core/src/main/golang/native/config/process.go`, `TunService.kt`, `ServiceStore.kt`):
  - При загрузке профиля CMFA принудительно сбрасывает YAML-секцию `tun:` (`cfg.Tun.Enable = false`, `AutoRoute = false`, `AutoDetectInterface = false`).
  - Флаги `allowBypass` (по умолчанию `true`) и `allowIpv6` (по умолчанию `false`) хранятся исключительно в настройках приложения (`ServiceStore`) и передаются напрямую в Android `VpnService.Builder` — задать или переопределить их из YAML-подписки невозможно.
  - `tun.exclude-package` CMFA также не применяет на уровне ядра (разделение трафика там работает через `RULE-SET,ru_apps,DIRECT`/`🇷🇺 Российский трафик` либо ручной Access Control).
- **Статус:** По решению владельца `templates/sub.html` оставлен без изменений; если понадобится гарантировать отключение обхода и перехват/блок IPv6 у новых пользователей Android, параметры задаются вручную в `Настройки → Сеть` в CMFA (или пересмотром рекомендации в пользу клиента с нужными дефолтами).

### [ROUTING-IP-DETECT] Перенос `ip-geo-detect` выше `my-rules` (опционально на будущее)
- **Текущая схема (2026-12-17):** `RULE-SET,ip-geo-detect,DIRECT` (`category-ip-geo-detect.mrs`, 1705 доменов через jsDelivr) стоит на шаге 5.9 (после сервисов/`geosite-google`, до `ru-bundle`, `google-geoip`, `rknasnblock`). `DOMAIN-SUFFIX,ua` в `my-rules.yaml` перекрывает `2ip.ua` и `myip.com.ua`, поэтому они вынесены выше в `my-rules-direct.yaml` вместе с недостающими системными/SDK гео-определялками.
- **Проверено по спискам (0 пересечений со всеми сервисными rule-set'ами):**
  - В `my-rules.yaml` пересечение только одно — `DOMAIN-SUFFIX,ua`.
  - В `oisd_small` пересечение одно — `geoplugin.net`.
- **Трейдоффы переноса `ip-geo-detect` выше `my-rules` в `src/build.js`:**
  - *Плюс:* любые новые `.ua`-чекеры из будущих обновлений `v2fly` автоматически перебьют `DOMAIN-SUFFIX,ua` без ручного добавления в `my-rules-direct.yaml`.
  - *Минусы:* `geoplugin.net` пройдёт в `DIRECT` мимо `oisd`; нельзя будет вручную завернуть чекер из `v2fly` через `my-rules.yaml` в VPN; потребуется правка `src/build.js`, запуск CI и пересборка через `buildvpn`.

---

## Подробная дорожная карта и архитектура будущего
Детальный план по Zero-Trust безопасности серверов, Telegram-боту, Omarchy Matte Black WebApp и безопасной генерации ключей без SSH вынесен в:
👉 **`FUTURE_PLANS.md`**



# 🚀 AI Proxy Router v2

> **Чистая SNI-маршрутизация нейросетей через SOCKS5-прокси + строгий Kill Switch статичного IP для Amnezia VPN (2.0 / 3.1) и 3x-ui (VLESS / Xray).**  
> Решает проблему региональных ограничений (*Gemini `"GL":"RU"`, Google AI Studio, Antigravity, Claude, ChatGPT, Cursor*) и гарантирует, что нейросети **всегда видят один и тот же статичный IP**. Если прокси упал или его IP изменился — доступ к нейросетям блокируется, а YouTube и остальные сайты продолжают работать напрямую через VPS без рекламы.

---

## ⚡ Что нового в v2

- **Чистая SNI-маршрутизация вместо `ipset` и `goog.json`**: больше нет устаревших IP-адресов от `dig`, нет утечек при смене IP у Cloudflare, а чужие сайты на Google Cloud больше не улетают в прокси.
- **Строгий Kill Switch по эталонному IP (`ai-proxy-watchdog.timer`)**: каждые 30 секунд проверяет реальный внешний IP через SOCKS5-прокси. Если прокси не отвечает или внешний IP не совпадает с закреплённым — мгновенно блокирует трафик к прокси (TCP RST), не трогая YouTube и обычные сайты. Как только прокси восстанавливается — снимает блок автоматически.
- **Telegram-уведомления с автопоиском `chat_id`**: присылает алерт при падении прокси, подмене IP, восстановлении и замене прокси.
- **Защита от QUIC и ECH**: UDP 443 отклоняется через `REJECT` (мгновенный откат браузера на TCP без пауз), а `cloudflare-ech.com` по умолчанию отправляется в прокси.
- **Быстрая замена прокси (`5) Заменить сервер прокси`)**: обновляет `sing-box`, `3x-ui`, `proxyrun`, `iptables` и закреплённый IP в Kill Switch одной операцией.
- **Отдельный файл доменов (`/etc/ai-proxy-router/domains.conf`)**: правка и пересборка `sing-box` через пункт меню `12`.
- **Безопасность и чистый откат**: пароли и токен бота хранятся только в `/etc/ai-proxy-router/config.env` (`chmod 600`), `~/.bashrc` больше не содержит пароль, логи `sing-box` переведены в `warn`, а удаление использует собственные цепочки `AI_PROXY_*` и не сбрасывает правила Docker.

---

## ⚡ Быстрый старт

Запустите скрипт на сервере под `root`:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/pylcov/ai-proxy-router/v2/setup-ai-proxy.sh)
```

Или локально из ветки `v2`:

```bash
chmod +x setup-ai-proxy.sh
./setup-ai-proxy.sh
```

---

## ⚙️ Как устроена маршрутизация в v2

```
[ Keenetic (AmneziaWG 2.0) / Телефоны и ПК (AmneziaWG 3.1) ]
                            │
                            ▼
┌── VPS (Нидерланды) ─────────────────────────────────────────────────────┐
│                                                                         │
│  iptables (цепочки AI_PROXY_NAT / AI_PROXY_FORWARD):                    │
│  ├── UDP 443 ──► REJECT (мгновенный откат QUIC → TCP)                   │
│  └── TCP 80,443 от Amnezia ──► sing-box (:12345, action: sniff)         │
│        ├── YouTube домены ───────────────► direct (NL, без рекламы)     │
│        ├── AI домены + cloudflare-ech ───► ai-proxy (SOCKS5)            │
│        └── всё остальное (final) ────────► direct (NL)                  │
│                                                                         │
│  Watchdog (каждые 30с, gid ai-watchdog):                                │
│  └── Проверяет внешний IP прокси == EXPECTED_EXIT_IP                    │
│      ├── OK ──► AI_PROXY_KILLSWITCH пуста                               │
│      └── DOWN / другой IP ──► REJECT к прокси + алерт в Telegram        │
└─────────────────────────────────────────────────────────────────────────┘
```

---

## 📋 Пункты меню

1. **3x-ui (VLESS / Xray)** — настройка outbound `ai-proxy`, обход YouTube и Kill Switch.
2. **Amnezia VPN v2** — SNI-маршрутизация для всех контейнеров (`amnezia-awg2`, `amnezia-awg3`) + Kill Switch.
3. **Консольные CLI** — `/usr/local/bin/proxyrun` и алиасы (`agy`, `claude`, `codex`, `gemini`, `opencode`, `aider`, `cursor`) без паролей в `~/.bashrc`.
4. **Установить всё сразу**.
5. **Заменить сервер прокси** — без переустановки, с автоматическим обновлением эталонного IP для Kill Switch.
6. **Тест прокси** — проверяет внешний IP, Google/Gemini, ChatGPT, Claude, Perplexity.
7. **Тест текущего соединения** — проверка напрямую с сервера.
8. **Удалить прокси** — чистый откат только цепочек `AI_PROXY_*` без сброса Docker.
9. **Статус, Kill Switch и сервисы**.
10. **Управление IPv6**.
11. **Настроить / протестировать Kill Switch и Telegram-алерты** (включая ручной тест блокировки `--force-block`).
12. **Редактировать список AI-доменов** (`/etc/ai-proxy-router/domains.conf`).

---

## 🔍 Как проверить после установки

1. С устройства за Keenetic и с телефона через VPN открыть:
   - `https://chatgpt.com/cdn-cgi/trace` → `ip=` должен быть IP вашего прокси.
   - `https://claude.ai/cdn-cgi/trace` → `ip=` должен быть IP вашего прокси.
   - `https://api.ipify.org` → IP вашего VPS (NL), то есть обычный трафик и YouTube идут напрямую.
2. Проверить Kill Switch: в меню `11 -> 4` (включить тест блокировки) → `chatgpt.com` и `claude.ai` должны перестать открываться, а YouTube продолжит работать. Затем `11 -> 5` — всё сразу вернётся.

---

## 🔄 Еженедельные шифрованные бэкапы и быстрый переезд на новый VPS

В репозитории есть скрипт `vpn-backup-migrate.sh` для автоматических еженедельных бэкапов в Telegram (шифрование **AES-256-CBC + PBKDF2**) и развёртывания точного клона сервера на чистой Ubuntu 22/24 одной командой:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/pylcov/ai-proxy-router/v2/vpn-backup-migrate.sh)
```

- **Пункт 1:** настраивает еженедельный таймер (`vpn-backup.timer`, каждое воскресенье в 04:00), подхватывает Telegram-бота из `config.env`, задаёт пароль шифрования и сразу делает первый бэкап конфигов + 1-разовый снапшот Docker-образов Amnezia (если >45 МБ — сам делит на части для Telegram).
- **Что бэкапится:** все контейнеры `amnezia-*` (`awg0.conf`, приватные ключи, PSK, `clientsTable`, порты и сеть `amn0`), конфиги и домены AI Proxy Router v2, `sing-box`, Kill Switch, `sysctl` (BBR + IPv6) и опционально `3x-ui`.
- **Переезд на новый чистый VPS:**
  1. Скачай из Telegram последний `vpn-config-*.tar.gz.enc` и 1-разовый `vpn-images-*.tar.gz.enc` (или папку с частями) на новый сервер.
  2. Запусти:
     ```bash
     curl -fsSL https://raw.githubusercontent.com/pylcov/ai-proxy-router/v2/vpn-backup-migrate.sh -o /usr/local/bin/vpn-backup-migrate.sh
     chmod +x /usr/local/bin/vpn-backup-migrate.sh
     /usr/local/bin/vpn-backup-migrate.sh restore /root/vpn-config-*.tar.gz.enc /root/vpn-images-*.tar.gz.enc
     ```
  3. Поменяй A-запись своего домена на IP нового сервера — Кинетик и телефоны подключатся сами без перевыпуска конфигов.

---

## 📄 Лицензия

MIT

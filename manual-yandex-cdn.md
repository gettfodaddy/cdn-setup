# Ручная установка Remnawave за Yandex Cloud CDN

Это пошаговая ручная инструкция по основной ветке `yandex-cdn.sh` из приложенного файла. Она описывает Ubuntu/Debian, системный nginx на публичном `:443`, сертификат origin через Certbot, Xray XHTTP на `127.0.0.1:4443`, режим `mask=off` и стандартный TCP-тюнинг.

В инструкции служебная метка установщика заменена на `manual`: это влияет на имена создаваемых файлов и конфигураций. Сам исходный скрипт сохранён отдельно без изменений в `yandex-cdn-original.sh`.

## Что заменить перед началом

- `<ORIGIN>` — отдельный домен источника, например `origin.example.com`.
- `<CDN>` — отдельный домен для клиентов, например `cdn.example.com`.
- `<EMAIL>` — действующий адрес электронной почты.
- `<PANEL_IP>` — публичный IP панели Remnawave, если доступ к порту ноды будет ограничен этим адресом.
- `<NODE_IMAGE>` — образ ноды, совместимый с установленной версией панели.
- `<SECRET_KEY>` — секрет ноды из панели Remnawave.

Не вводите угловые скобки буквально. Выполняйте серверные команды от root или добавляйте `sudo`.

## Схема

```text
Клиент --TLS:443--> Эдж Yandex CDN --HTTPS, SNI/Host=<ORIGIN>--> nginx :443
                                                               |
                                                               +--> Xray XHTTP 127.0.0.1:4443
```

`<ORIGIN>` указывает A-записью на сервер. `<CDN>` указывает CNAME-записью на адрес CDN-ресурса Яндекса. В панели Remnawave Host использует `<CDN>:443`; Xray inbound остаётся локальным на `127.0.0.1:4443`.

## 1. Сохранить существующие настройки и проверить сервер

Перед изменениями сохраните конфиги:

```bash
mkdir -p /root/manual-backup
cp -a /etc/nginx /root/manual-backup/nginx
cp -a /etc/letsencrypt /root/manual-backup/letsencrypt 2>/dev/null || true
cp -a /etc/sysctl.d /root/manual-backup/sysctl.d
cp -a /etc/logrotate.d/nginx /root/manual-backup/nginx-logrotate 2>/dev/null || true
cp -a /opt/remnanode /root/manual-backup/remnanode 2>/dev/null || true
```

Проверьте ОС, свободное место, адреса и слушающие порты:

```bash
cat /etc/os-release
df -h /
ip -br addr
ss -lntp
```

Основная схема требует свободные TCP-порты `80` и `443`. Если `443` занят Xray/Reality, не выполняйте конфигурацию nginx из этой инструкции без адаптации: в исходном скрипте для этого отдельная ветка `front=reality`.

## 2. Настроить DNS origin

У DNS-провайдера создайте:

```text
<ORIGIN>  A  <публичный IPv4 сервера>
```

Установите DNS-утилиты и проверьте разрешение домена:

```bash
apt-get update
apt-get install -y dnsutils
dig +short A <ORIGIN>
```

Ответ `dig` должен содержать публичный IPv4 этого сервера. Для выпуска сертификата входящий TCP `80` должен доходить до nginx. Домен `<CDN>` пока можно не направлять на Яндекс: его CNAME появится после создания CDN-ресурса.

## 3. Установить пакеты и включить nginx

```bash
apt-get update
apt-get install -y --no-install-recommends \
  nginx certbot openssl curl ca-certificates dnsutils logrotate python3

mkdir -p /var/www/html/.well-known/acme-challenge
systemctl enable nginx
```

До запуска проверьте владельцев `80` и `443`:

```bash
ss -lntp | grep -E ':(80|443)\b'
```

Не останавливайте найденную службу, пока не выяснили, что именно она обслуживает.

## 4. Открыть TCP 80 и 443 в локальном firewall

Для UFW, если он активен:

```bash
ufw allow 80/tcp
ufw allow 443/tcp
ufw status
```

Для firewalld:

```bash
firewall-cmd --permanent --add-port=80/tcp
firewall-cmd --permanent --add-port=443/tcp
firewall-cmd --reload
```

Эти команды не меняют firewall в панели хостинга: правила провайдера на `80/tcp` и `443/tcp` проверьте отдельно.

## 5. Создать временный HTTP-конфиг для Certbot

Создайте `/etc/nginx/sites-available/manual-yandex-cdn.conf`:

```bash
cat > /etc/nginx/sites-available/manual-yandex-cdn.conf <<'EOF'
server {
    listen 80;
    server_name <ORIGIN> <CDN>;

    location ^~ /.well-known/acme-challenge/ {
        root /var/www/html;
        default_type "text/plain";
        try_files $uri =404;
    }

    location / {
        return 404;
    }
}
EOF
```

Замените `<ORIGIN>` и `<CDN>` прямо в файле. Включите сайт:

```bash
ln -sfn /etc/nginx/sites-available/manual-yandex-cdn.conf \
  /etc/nginx/sites-enabled/manual-yandex-cdn.conf
```

Если `/etc/nginx/sites-enabled/default` — именно стандартная страница nginx, отключите её ссылку, чтобы не было двух `default_server`. Сначала проверьте файл и убедитесь, что это не ваш сайт:

```bash
ls -l /etc/nginx/sites-enabled/default
```

Только если это стандартная конфигурация:

```bash
rm /etc/nginx/sites-enabled/default
```

Проверьте и запустите nginx:

```bash
nginx -t
systemctl restart nginx
systemctl is-active nginx
```

## 6. Выпустить сертификат для origin

Сертификат нужен на `<ORIGIN>` для HTTPS-соединения Яндекс CDN с origin-сервером:

```bash
certbot certonly \
  --webroot \
  --webroot-path /var/www/html \
  --cert-name <ORIGIN> \
  -d <ORIGIN> \
  --email <EMAIL> \
  --agree-tos \
  --non-interactive
```

Проверьте файлы:

```bash
test -r /etc/letsencrypt/live/<ORIGIN>/fullchain.pem && echo 'fullchain найден'
test -r /etc/letsencrypt/live/<ORIGIN>/privkey.pem && echo 'privkey найден'
```

Сертификат на `<CDN>` — отдельный сертификат, который выпускается/подключается в Yandex Certificate Manager (см. раздел 15).

## 7. Записать основной nginx-конфиг

Перезапишите `/etc/nginx/sites-available/manual-yandex-cdn.conf` таким содержимым:

```bash
cat > /etc/nginx/sites-available/manual-yandex-cdn.conf <<'EOF'
upstream xray_yandex_cdn {
    server 127.0.0.1:4443;
    keepalive 512;
    keepalive_requests 1000000;
    keepalive_timeout 300s;
}

server {
    listen 80;
    server_name <ORIGIN> <CDN>;

    # ACME-проверка Certbot доступна по HTTP.
    location ^~ /.well-known/acme-challenge/ {
        root /var/www/html;
        default_type "text/plain";
        try_files $uri =404;
    }

    location / {
        return 301 https://$host$request_uri;
    }
}

server {
    listen 443 ssl;
    http2 on;
    server_name <ORIGIN> <CDN>;

    ssl_certificate     /etc/letsencrypt/live/<ORIGIN>/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/<ORIGIN>/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_session_cache shared:manualyc:10m;
    ssl_session_timeout 1d;

    access_log /var/log/nginx/access.log combined buffer=64k flush=5s;

    location ^~ /.well-known/acme-challenge/ {
        root /var/www/html;
        default_type "text/plain";
        try_files $uri =404;
    }

    location / {
        proxy_pass http://xray_yandex_cdn;
        proxy_http_version 1.1;
        proxy_set_header Connection "";
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;

        proxy_buffering off;
        proxy_request_buffering off;
        proxy_cache off;
        add_header Cache-Control "no-store, no-cache, must-revalidate" always;
        add_header X-Accel-Buffering "no" always;

        client_max_body_size 0;
        client_body_timeout 3600s;
        proxy_connect_timeout 10s;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        send_timeout 3600s;
    }
}
EOF
```

Замените все `<ORIGIN>` и `<CDN>` в содержимом на реальные домены. Убедитесь, что ссылка в `sites-enabled` есть:

```bash
ln -sfn /etc/nginx/sites-available/manual-yandex-cdn.conf \
  /etc/nginx/sites-enabled/manual-yandex-cdn.conf
```

На nginx старше `1.25.1` используются две строки `listen 443 ssl;` и `http2 on;`. Для более старой версии замените их на:

```nginx
listen 443 ssl http2;
```

и удалите `http2 on;`.

## 8. Увеличить допустимый размер HTTP-заголовков

XHTTP packet-up передаёт uplink в HTTP-заголовках. Создайте `/etc/nginx/conf.d/manual-yandex-headers.conf`:

```bash
cat > /etc/nginx/conf.d/manual-yandex-headers.conf <<'EOF'
large_client_header_buffers 8 64k;
EOF
```

В стандартной конфигурации Ubuntu/Debian файлы `conf.d/*.conf` подключаются внутри секции `http`.

## 9. Добавить default-заглушку для неизвестных Host (по умолчанию скрипта)

Этот шаг допустим только если другой сайт не использует `default_server` на `80` или `443`. Файл `/etc/nginx/conf.d/00-manual-drop.conf`:

```bash
cat > /etc/nginx/conf.d/00-manual-drop.conf <<'EOF'
server {
    listen 80 default_server;
    server_name _;
    access_log off;
    return 444;
}

server {
    listen 443 ssl default_server;
    server_name _;
    access_log off;
    ssl_reject_handshake on;
    return 444;
}
EOF
```

Если nginx сообщает о повторном `default_server`, не оставляйте два таких блока. В исходном скрипте в этом случае заглушка отключается, чтобы не нарушить работу существующего сайта. На nginx старше `1.19.4` работает `ssl_reject_handshake`; для более старой версии исходный скрипт создаёт отдельный самоподписанный сертификат для default-блока.

Для IPv6 скрипт также добавляет `listen [::]:80 default_server;` и `listen [::]:443 ssl default_server;`, когда IPv6 включён. Добавляйте их только при включённом IPv6 и необходимости принимать на нём соединения.

## 10. Проверить nginx и применить конфиг

```bash
nginx -t
systemctl reload nginx
systemctl is-active nginx
ss -lntp | grep -E ':(80|443)\b'
```

Если `nginx -t` завершился ошибкой, не перезагружайте службу, пока не исправите указанный файл и строку.

## 11. Настроить автоматическое продление сертификата

Создайте deploy hook `/etc/letsencrypt/renewal-hooks/deploy/manual-yandex-cdn.sh`:

```bash
mkdir -p /etc/letsencrypt/renewal-hooks/deploy

cat > /etc/letsencrypt/renewal-hooks/deploy/manual-yandex-cdn.sh <<'EOF'
#!/bin/sh
nginx -t >/dev/null 2>&1 && systemctl reload nginx
EOF

chmod 755 /etc/letsencrypt/renewal-hooks/deploy/manual-yandex-cdn.sh
```

Включите timer Certbot и проверьте пробное продление:

```bash
systemctl enable --now certbot.timer
systemctl status certbot.timer --no-pager
certbot renew --dry-run
```

## 12. Настроить ротацию nginx-логов

Создайте `/etc/logrotate.d/nginx`:

```bash
cat > /etc/logrotate.d/nginx <<'EOF'
/var/log/nginx/*.log {
    daily
    missingok
    rotate 7
    compress
    delaycompress
    notifempty
    create 0640 www-data adm
    sharedscripts
    postrotate
        [ -s /run/nginx.pid ] && kill -USR1 "$(cat /run/nginx.pid)" 2>/dev/null || true
    endscript
}
EOF
```

## 13. Применить TCP-тюнинг

Создайте `/etc/sysctl.d/99-manual-cdn.conf`:

```bash
cat > /etc/sysctl.d/99-manual-cdn.conf <<'EOF'
# Manual: origin за Yandex CDN, XHTTP packet-up
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.core.rmem_default = 1048576
net.core.wmem_default = 1048576
net.ipv4.tcp_rmem = 4096 1048576 16777216
net.ipv4.tcp_wmem = 4096 1048576 16777216
net.core.netdev_max_backlog = 16384
net.core.somaxconn = 65535
net.ipv4.tcp_max_syn_backlog = 16384
net.ipv4.ip_local_port_range = 10240 60999
net.ipv4.tcp_fin_timeout = 15
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_max_tw_buckets = 1048576
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_notsent_lowat = 16384
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_keepalive_time = 600
net.ipv4.tcp_keepalive_intvl = 30
net.ipv4.tcp_keepalive_probes = 5
EOF

if [ -e /proc/sys/net/netfilter/nf_conntrack_max ]; then
  printf '%s\n' 'net.netfilter.nf_conntrack_max = 262144' >> /etc/sysctl.d/99-manual-cdn.conf
fi

modprobe tcp_bbr 2>/dev/null || true
sysctl -p /etc/sysctl.d/99-manual-cdn.conf
sysctl net.ipv4.tcp_congestion_control
```

Исходный скрипт резервирует локальный порт в `ip_local_reserved_ports` только если выбранный порт находится в диапазоне `10240–60999`; стандартный `4443` ниже этого диапазона, поэтому такая строка для него не добавляется. В контейнерной виртуализации часть sysctl может быть недоступна.

## 14. Поднять лимиты nginx

В `/etc/nginx/nginx.conf` добавьте в корневой контекст (обычно около `worker_processes`):

```nginx
worker_rlimit_nofile 65535;
```

Внутри `events { ... }` установите:

```nginx
worker_connections 16384;
```

Сохраните systemd override в `/etc/systemd/system/nginx.service.d/manual-limits.conf`:

```bash
mkdir -p /etc/systemd/system/nginx.service.d

cat > /etc/systemd/system/nginx.service.d/manual-limits.conf <<'EOF'
[Service]
LimitNOFILE=65535
EOF

systemctl daemon-reload
nginx -t
systemctl reload nginx
```

## 15. Включить сертификат CDN в Yandex Cloud

Этот сертификат предназначен для `<CDN>` и не заменяет сертификат `<ORIGIN>`.

1. В Yandex Certificate Manager создайте сертификат Let's Encrypt для `<CDN>` с проверкой DNS.
2. Скопируйте показанное Яндексом значение CNAME и добавьте DNS-запись:

   ```text
   _acme-challenge.<CDN>  CNAME  <значение-из-Certificate-Manager>
   ```

3. Дождитесь статуса `Issued`. Запись `_acme-challenge` не удаляйте: она нужна для продления.

## 16. Создать Cloud CDN-ресурс и DNS-записи

Создайте ресурс Cloud CDN со следующими параметрами:

| Поле | Значение |
|---|---|
| Доступ к контенту | Включён |
| Запрос контента | Из одного источника, тип «Сервер» |
| Домен источника | `<ORIGIN>` |
| Протокол к источнику | HTTPS |
| SNI источника | Включено, пользовательское значение `<ORIGIN>` |
| Host источника | Пользовательское значение `<ORIGIN>` |
| Домен CDN | `<CDN>` |
| Сертификат CDN | Сертификат `<CDN>` из Certificate Manager |
| Перенаправления | Выключены |
| TLS-профиль | Безопасный, TLS 1.2+ |
| Кеширование CDN/браузера | Выключено |
| Gzip/сегментация | Выключено |
| Методы | GET, HEAD; OPTIONS по необходимости |
| Дополнительные заголовки/CORS | Не добавлять |

После создания ресурса Яндекс покажет CNAME-адрес CDN. Добавьте:

```text
<ORIGIN>  A      <публичный IPv4 сервера>
<CDN>     CNAME  <адрес-ресурса-Яндекса>
```

Для `<CDN>` не должна оставаться A-запись на origin. Если используется Cloudflare для DNS, запись CDN должна быть DNS only, без проксирования через Cloudflare.

## 17. Создать XHTTP Config Profile в Remnawave

Скрипт сохраняет профиль в `/etc/manual/yandex-cdn-profile.json`. Создайте каталог:

```bash
mkdir -p /etc/manual
chmod 700 /etc/manual
```

Создайте `/etc/manual/yandex-cdn-profile.json` со следующим содержимым:

```bash
cat > /etc/manual/yandex-cdn-profile.json <<'EOF'
{
  "log": { "loglevel": "warning" },
  "inbounds": [
    {
      "tag": "VLESS_XHTTP_CDN",
      "listen": "127.0.0.1",
      "port": 4443,
      "protocol": "vless",
      "settings": { "clients": [], "decryption": "none" },
      "sniffing": { "enabled": true, "destOverride": ["http", "tls", "quic"] },
      "streamSettings": {
        "network": "xhttp",
        "security": "none",
        "xhttpSettings": {
          "mode": "packet-up",
          "path": "/",
          "extra": {
            "mode": "packet-up",
            "path": "/",
            "uplinkHTTPMethod": "GET",
            "xPaddingHeader": "X-Cache",
            "xPaddingKey": "_dc",
            "xPaddingMethod": "tokenish",
            "xPaddingObfsMode": true,
            "xPaddingPlacement": "queryInHeader",
            "uplinkDataPlacement": "header",
            "uplinkDataKey": "X-Request-Trace",
            "scMaxEachPostBytes": 24000,
            "scMinPostsIntervalMs": 10,
            "serverMaxHeaderBytes": 65536
          }
        }
      }
    }
  ],
  "outbounds": [
    { "tag": "DIRECT", "protocol": "freedom" },
    { "tag": "BLOCK", "protocol": "blackhole" }
  ],
  "routing": {
    "rules": [
      { "type": "field", "protocol": ["bittorrent"], "outboundTag": "BLOCK" }
    ]
  }
}
EOF

chmod 600 /etc/manual/yandex-cdn-profile.json
python3 -m json.tool /etc/manual/yandex-cdn-profile.json >/dev/null
```

В Remnawave:

1. Откройте **Config Profiles** и создайте профиль `Yandex-CDN`.
2. Вставьте содержимое JSON целиком и сохраните.
3. Назначьте профиль ноде.
4. Включите в профиле inbound с тегом `VLESS_XHTTP_CDN`.

## 18. Подключить или создать remnanode

### Если нода уже есть

Не перезаписывайте её `.env` или Compose-файл, если там есть собственные параметры или volumes. Проверьте, что нода подключена и профиль назначен. После включения профиля ядро должно слушать локальный порт:

```bash
ss -lntp | grep ':4443'
docker ps
```

### Если нужно создать контейнер ноды

Если Docker отсутствует, установите его способом, который использует скрипт:

```bash
curl -fsSL https://get.docker.com -o /tmp/get-docker.sh
sh /tmp/get-docker.sh
systemctl enable --now docker
docker compose version
```

Создайте `/opt/remnanode/.env`. Скопируйте `SECRET_KEY` из созданной ноды в панели:

```bash
mkdir -p /opt/remnanode
cat > /opt/remnanode/.env <<'EOF'
NODE_PORT=2222
SECRET_KEY=<SECRET_KEY>
EOF
chmod 600 /opt/remnanode/.env
```

Создайте `/opt/remnanode/docker-compose.yml`:

```yaml
services:
  remnanode:
    container_name: remnanode
    hostname: remnanode
    image: <NODE_IMAGE>
    restart: always
    network_mode: host
    env_file:
      - .env
    ulimits:
      nofile:
        soft: 1048576
        hard: 1048576
    logging:
      driver: json-file
      options:
        max-size: "20m"
        max-file: "3"
```

Подставьте образ ноды, совместимый с версией панели. Запустите контейнер:

```bash
cd /opt/remnanode
docker compose pull
docker compose up -d --force-recreate
docker compose ps
docker compose logs --tail 50 remnanode
ss -lntp | grep ':2222'
```

В панели хостинга разрешите TCP `2222`. Если панель имеет постоянный IP, можно ограничить правило им. Для UFW:

```bash
ufw allow from <PANEL_IP> to any port 2222 proto tcp
```

Панель должна подключиться к ноде; затем назначьте ей профиль `Yandex-CDN` и включите inbound.

## 19. Создать Host в Remnawave

Создайте Host для `VLESS_XHTTP_CDN`:

| Поле | Значение |
|---|---|
| Address | `<CDN>` |
| Port | `443` |
| SNI | `<CDN>` |
| Security | TLS |
| ALPN | `h2,http/1.1` |
| Fingerprint | `firefox` |
| Host | пусто или `<CDN>` |
| Path | пусто (в inbound путь `/`) |

В расширенных настройках XHTTP укажите extra, совпадающий с inbound:

```json
{"mode":"packet-up","path":"/","uplinkHTTPMethod":"GET","xPaddingHeader":"X-Cache","xPaddingKey":"_dc","xPaddingMethod":"tokenish","xPaddingObfsMode":true,"xPaddingPlacement":"queryInHeader","uplinkDataPlacement":"header","uplinkDataKey":"X-Request-Trace","scMaxEachPostBytes":24000,"scMinPostsIntervalMs":10,"serverMaxHeaderBytes":65536}
```

Порт `443` относится к Host; не меняйте на него порт inbound `4443`. Добавьте inbound в нужный Internal Squad, иначе Host не появится у пользователей в подписке.

## 20. Финальные проверки

```bash
nginx -t
systemctl is-active nginx
systemctl status certbot.timer --no-pager
ss -lntp | grep -E ':(80|443|4443|2222)\b'
test -r /etc/letsencrypt/live/<ORIGIN>/fullchain.pem && echo 'fullchain читается'
test -r /etc/letsencrypt/live/<ORIGIN>/privkey.pem && echo 'privkey читается'
curl -kI --resolve <ORIGIN>:443:127.0.0.1 https://<ORIGIN>/
docker compose -f /opt/remnanode/docker-compose.yml ps
```

До назначения профиля и запуска Xray ответ nginx на запрос туннеля может быть `502`. После того как нода подключится, профиль назначен, а inbound включён, проверьте повторно. Для `mask=off` корень `/` направляется в ядро; без полноценного XHTTP-запроса ответ `400` сам по себе не доказывает неисправность.

## Отдельные ветки исходного скрипта

Эта инструкция не объединяет с основной веткой следующие варианты, потому что они меняют файлы и схему:

- **Свой сертификат (`cert=own`)**: вместо Certbot указываются проверенные файлы сертификата и ключа. Их продление и `systemctl reload nginx` после обновления обеспечивает владелец.
- **Маска `root`**: nginx отвечает `200 ok` только на `/`, прочие пути идут в Xray.
- **Маски `path`/`sessions`**: nginx проксирует только заданный путь или пути сессий; создаются `/var/www/manual-decoy/index.html` и `404.html`.
- **`front=reality`**: внешний `:443` остаётся за Reality, nginx слушает `127.0.0.1:<DEST_PORT>`, а `dest`/`target` Reality должны быть настроены согласованно.
- **`no-tune`**: пропускает sysctl и лимиты nginx.
- **`no-node`**: не меняет контейнер ноды, но профиль для ручного добавления остаётся отдельной операцией.

Исходный скрипт также ведёт собственные резервные копии, журнал и файл состояния для повторного запуска. Для ручной установки runtime-функций эти служебные файлы не нужны; выше сохранены и воспроизведены создаваемые рабочие конфиги и настройки основной ветки.

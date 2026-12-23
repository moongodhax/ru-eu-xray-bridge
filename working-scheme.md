# Рабочая схема Happ → Hysteria2/Xray → WireGuard → сервер Б

Документ описывает рабочую конфигурацию, проверенную на серверах А и Б.

## Результат

Клиент Windows подключается через приложение Happ по протоколу Hysteria2. Входящий Hysteria2 принимается Xray-core на сервере А. Исходящий трафик Xray направляется через существующий WireGuard-туннель на сервер Б. Сервер Б выполняет NAT, поэтому внешние сайты видят адрес сервера Б.

```text
Windows Happ
    │ Hysteria2, UDP/443
    ▼
Сервер А
    │ Xray-core, Hysteria2 inbound
    │ outbound freedom с исходным адресом 10.200.0.1
    ▼
WireGuard wg-eu
    │ А 10.200.0.1/30
    │ Б 10.200.0.2/30
    ▼
Сервер Б
    │ forwarding + masquerade
    ▼
Интернет
```

Проверенный внешний адрес клиента через Happ:

```text
<B_PUBLIC_IP>
```

## Серверы

| Роль | Адрес | WireGuard |
|---|---|---|
| А | `<A_PUBLIC_IP>` | сервер, `10.200.0.1/30`, UDP/51820 |
| Б | `<B_PUBLIC_IP>` | клиент, `10.200.0.2/30`, UDP/35180 |

Домен сервера А:

```text
<HY2_DOMAIN>
```

DNS A-запись домена указывает на `<A_PUBLIC_IP>`.

Пароли root и фактический пароль Hysteria2 в документ не включаются.

## Почему используется Xray-core

В этой схеме Hysteria2 работает так же, как в `autoXRAY`.

Отдельный официальный бинарник `hysteria` не используется. Сервером Hysteria2 выступает Xray-core:

```text
/usr/local/bin/xray
```

Сервис:

```text
xray.service
```

Основной конфиг:

```text
/usr/local/etc/xray/config.json
```

## Установка сертификата

Для домена выпущен сертификат Let’s Encrypt через certbot. Сертификаты копируются для доступа пользователю `xray`:

```text
/var/lib/xray/cert/fullchain.pem
/var/lib/xray/cert/privkey.pem
```

Nginx использовался для подготовки инфраструктуры и ACME, но в итоговой схеме отключен, чтобы Xray мог самостоятельно использовать UDP/443. WireGuard использует UDP/51820, поэтому порты не конфликтуют.

При продлении сертификата deploy-hook копирует новые файлы в `/var/lib/xray/cert` и перезапускает Xray.

## Hysteria2 inbound на сервере А

В Xray настроен inbound со следующими параметрами:

```json
{
  "tag": "Hysteria2",
  "listen": "0.0.0.0",
  "port": 443,
  "protocol": "hysteria",
  "settings": {
    "version": 2,
    "clients": [
      {
        "auth": "SHORT_ID"
      }
    ]
  },
  "streamSettings": {
    "network": "hysteria",
    "security": "tls",
    "tlsSettings": {
      "serverName": "<HY2_DOMAIN>",
      "alpn": ["h3"],
      "certificates": [
        {
          "certificateFile": "/var/lib/xray/cert/fullchain.pem",
          "keyFile": "/var/lib/xray/cert/privkey.pem"
        }
      ]
    },
    "hysteriaSettings": {
      "version": 2
    }
  }
}
```

Xray слушает:

```text
UDP/443
```

## Ссылка для Happ

Формат рабочей ссылки:

```text
hy2://SHORT_ID@<HY2_DOMAIN>:443/?sni=<HY2_DOMAIN>&alpn=h3#Hysteria2
```

Клиент Happ работает с этой схемой. В реальной ссылке вместо `SHORT_ID` используется значение из `clients[].auth`.

Самоподписанный сертификат и `insecure=1` не нужны, поскольку используется сертификат Let’s Encrypt.

## WireGuard между А и Б

### Сервер А

Файл:

```text
/etc/wireguard/wg-eu.conf
```

Основные параметры:

```ini
[Interface]
Address = 10.200.0.1/30
ListenPort = 51820
Table = off
MTU = 1280

[Peer]
# public key сервера Б
AllowedIPs = 0.0.0.0/0
Endpoint = <B_PUBLIC_IP>:35180
PersistentKeepalive = 25
```

На А WireGuard включен в автозапуск:

```bash
systemctl enable wg-quick@wg-eu
```

### Сервер Б

Файл:

```text
/etc/wireguard/wg-eu.conf
```

Основные параметры:

```ini
[Interface]
Address = 10.200.0.2/30
ListenPort = 35180
Table = off
MTU = 1280

[Peer]
# public key сервера А
AllowedIPs = 10.200.0.1/32
Endpoint = <A_PUBLIC_IP>:51820
PersistentKeepalive = 25
```

Б инициирует WireGuard-подключение к А. Роли не меняются.

## Маршрутизация трафика Xray через Б

В Xray outbound `direct` задан исходный адрес WireGuard А:

```json
{
  "tag": "direct",
  "protocol": "freedom",
  "sendThrough": "10.200.0.1",
  "settings": {
    "domainStrategy": "UseIPv4"
  }
}
```

На А создана отдельная таблица маршрутов:

```text
таблица 200
default dev wg-eu
```

В `wg-eu.conf` используются hooks:

```ini
PostUp = ip route replace default dev %i table 200; ip rule add pref 100 from 10.200.0.1/32 table 200 2>/dev/null || true
PostDown = ip rule del pref 100 from 10.200.0.1/32 table 200 2>/dev/null || true; ip route del default dev %i table 200 2>/dev/null || true
```

Итоговое правило:

```text
from 10.200.0.1 lookup 200
```

Обычный трафик управления сервером А остается через его основной интерфейс. Через Б направляется трафик, который Xray создает с исходным адресом `10.200.0.1`.

Не следует отправлять весь default route сервера А через WG без policy routing. Это может сломать SSH и создать маршрутную петлю до WireGuard endpoint.

## Сервер Б. Forwarding и NAT

На Б включен IPv4 forwarding:

```bash
sysctl net.ipv4.ip_forward
```

Ожидаемое значение:

```text
net.ipv4.ip_forward = 1
```

NAT выполняется для трафика WireGuard-подсети:

```text
10.200.0.0/30 → внешний интерфейс Б
```

Используется masquerade на интерфейсе `eth0`.

Для вложенного UDP WireGuard и TCP-трафика добавлен MSS clamping на Б. MTU WireGuard на обоих серверах установлен в `1280`.

## DNS

DNS является важной частью схемы. Если Xray использует системный DNS А, YouTube и Instagram могут получать другие CDN edge-адреса. Некоторые из них закрывали TLS-соединение для выхода через IP Б.

На Б запущен `dnsmasq`, доступный только через WireGuard:

```text
10.200.0.2:53
```

Пример конфигурации:

```ini
interface=wg-eu
listen-address=10.200.0.2
bind-interfaces
no-resolv
server=1.1.1.1
cache-size=1000
```

Xray использует DNS Б:

```json
{
  "dns": {
    "servers": ["10.200.0.2"],
    "queryStrategy": "UseIPv4"
  }
}
```

`UseIPv4` обязателен, поскольку через текущую схему IPv6 не маршрутизируется.

## Проверка

Проверка WireGuard на А:

```bash
wg show wg-eu
```

Должен быть свежий `latest handshake` с peer Б.

Проверка маршрута:

```bash
ip route get 1.1.1.1 from 10.200.0.1
```

Ожидаемый результат содержит:

```text
dev wg-eu table 200
```

Проверка выхода напрямую с А:

```bash
curl https://ifconfig.me
```

Ожидаемый адрес:

```text
<A_PUBLIC_IP>
```

Проверка выхода через WireGuard на Б:

```bash
curl --interface 10.200.0.1 https://ifconfig.me
```

Ожидаемый адрес:

```text
<B_PUBLIC_IP>
```

Проверка через Hysteria2 должна вернуть адрес Б:

```text
<B_PUBLIC_IP>
```

## Диагностика проблем

Если Happ показывает подключение, но сайты не открываются, проверки выполняются в таком порядке:

1. `systemctl status xray`
2. `ss -lunp | grep :443`
3. `wg show wg-eu`
4. `ip route get 1.1.1.1 from 10.200.0.1`
5. Проверка выхода через `curl --interface 10.200.0.1`
6. Проверка DNS Xray через `10.200.0.2`
7. Проверка MTU и MSS
8. Проверка forwarding и masquerade на Б

TLS-ошибки только у отдельных крупных сайтов могут быть следствием неподходящего CDN edge-адреса. В такой ситуации нужно проверить, что Xray использует DNS Б, а не системный DNS А.

## Рабочее состояние

На момент подготовки документа:

- Hysteria2 через Xray-core работает
- клиент Happ подключается и передает трафик
- внешний адрес клиента — адрес сервера Б
- WireGuard инициируется сервером Б к серверу А
- Xray-трафик идет через `wg-eu`
- DNS Xray идет через `10.200.0.2`
- YouTube и Instagram проходят TLS-проверку

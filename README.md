# MoonRay

## Требования

Нужны два Debian или Ubuntu сервера с root-доступом. На сервере А должен быть UDP/443 и UDP/51820, на сервере Б — UDP/35180. Для выпуска сертификата домен сервера А должен иметь A-запись на его публичный IP.

## Установка

Скачайте скрипт на сервер А и сделайте его исполняемым:

```bash
curl -fsSLo setup-a.sh https://github.com/moongodhax/ru-eu-xray-bridge/raw/refs/heads/main/setup-a.sh
chmod +x setup-a.sh
```

Выполните его:

```bash
sudo ./setup-a.sh --domain <HY2_DOMAIN>
```

Скачайте скрипт на сервер Б:

```bash
curl -fsSLo setup-b.sh https://github.com/moongodhax/ru-eu-xray-bridge/raw/refs/heads/main/setup-b.sh
chmod +x setup-b.sh
```

Подставьте публичный ключ А из вывода первого скрипта:

```bash
sudo ./setup-b.sh --a-ip <A_PUBLIC_IP> --a-public-key <WG_A_PUBLIC_KEY>
```

Затем на сервере А передайте ключ Б и повторите настройку:

```bash
sudo ./setup-a.sh --domain <HY2_DOMAIN> --b-public-key <WG_B_PUBLIC_KEY>
```

Приватные ключи скрипты не печатают.

## Happ

После второго запуска на сервере А выводятся две ссылки. `MoonRay` — HTTPS-подписка. `MoonRay Hy2` — отдельная ссылка Hysteria2. Импортируйте подписку в Happ на desktop или mobile, используя ссылку подписки. Проверьте внешний IP через Happ, он должен соответствовать серверу Б.

## Диагностика

На А:

```bash
wg show wg-eu
systemctl is-active wg-quick@wg-eu
systemctl is-active xray
ip route get 1.1.1.1 from 10.200.0.1
curl --interface 10.200.0.1 https://ifconfig.me
```

На Б:

```bash
wg show wg-eu
systemctl is-active wg-quick@wg-eu
systemctl is-active dnsmasq
sysctl net.ipv4.ip_forward
sudo nft list ruleset
```

Резервные копии изменённых конфигураций находятся в `/var/backups/moonray/`.

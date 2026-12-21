# openwrt-image

Сборка собственной прошивки OpenWrt для роутера **SNR-CPE-ME2-Lite**
(платформа ramips/mt7621) через официальный Image Builder.

Репозиторий ничего не компилирует сам: скрипт скачивает готовый Image Builder,
достаёт нужные пакеты и патчит образ файлами из `files/`. В итоговый образ
попадают:

- базовая система OpenWrt 25.12.7 с LuCI (`luci`, `luci-ssl`),
  `luci-app-attendedsysupgrade` + `owut` для обновления прошивки с устройства,
  `openssh-sftp-server`, `curl`, `jshn`;
- **steer** — движок маршрутизации трафика и обхода блокировок, с веб-интерфейсом
  **SteerUI** в LuCI (раздел *Services → SteerUI*). По правилам он распределяет
  трафик устройств по «выходам» (VLESS, Hysteria2, Trojan, Shadowsocks, VMess,
  SOCKS, HTTP, AmneziaWG, сетевые интерфейсы, группы, xsteer), поднимает
  зашифрованный DNS-резолвер и интегрирован с zapret2. Пакеты берутся из
  `splify2/steer` (последний релиз) и ветки `steerui-dist` репозитория `splify2/releases`;
- **tunnelgate** — клиент удалённого доступа к роутеру за NAT через обратные
  SSH-туннели. Само устройство подключается к отдельному серверу tunnelgate;
  нужен развёрнутый сервер, без него клиент просто не используется.

## Сборка

Требования: Linux x86_64, `bash`, `curl`, `tar`, `zstd` (Image Builder в
формате `.tar.zst`), `sha256sum`, GNU `make`.

```sh
./build.sh
```

Скрипт делает по порядку:

1. Скачивает `sha256sums` и архив Image Builder для ramips/mt7621 в `downloads/`,
   проверяет sha256 и распаковывает его в корень репозитория (повторные запуски
   используют уже скачанный архив и распакованный builder).
2. Скачивает последний релиз `steer-core` под архитектуру `mipsel_24kc` и пакет
   `luci-app-steer`, кладёт их в `packages/` builder'а.
3. Скачивает исходники tunnelgate (`Ron788/tunnelgate`, по умолчанию ветка `dev`)
   и раскладывает клиентскую часть в `files/`:
   - `/usr/share/tunnelgate/` — весь каталог `client/`, чтобы `install.sh` можно
     было запустить прямо с роутера;
   - `/etc/tunnelgate/tunnel.sh` — сам клиент, с правами 0700;
   - `/etc/init.d/tunnelgate` и симлинк `/etc/rc.d/S95tunnelgate` — автозапуск;
   - `/etc/sysupgrade.conf` — сохранение настроек tunnelgate при обновлении
     прошивки.
4. Собирает образ с overlay `files/`.

Image Builder при необходимости запускается через `unshare -r` (пользовательские
namespaces), чтобы `chown` внутри сборки работал без root. Если namespaces
недоступны, запускайте от root.

Готовые образы (`.bin`, factory/sysupgrade) появляются в
`openwrt-imagebuilder-25.12.7-ramips-mt7621.Linux-x86_64/bin/targets/ramips/mt7621/`.

Версию tunnelgate можно закрепить:

```sh
TUNNELGATE_REF=main ./build.sh
```

## Что где лежит

| Путь | Назначение |
| --- | --- |
| `build.sh` | Весь процесс сборки: загрузка, проверка, сборка образа |
| `files/` | Overlay поверх образа. Рукописный здесь только `etc/uci-defaults/99-steer-migrate` — при первом запуске после прошивки он вызывает `steer plugin migrate` и обновляет формат конфигов steer |
| `downloads/` | Кэш загрузок. Не версионируется |
| `openwrt-imagebuilder-*/` | Распакованный Image Builder. Не версионируется |

Остальные файлы в `files/` (tunnelgate, `sysupgrade.conf`) `build.sh`
генерирует на каждой сборке — редактировать их там бессмысленно, правки
перезапишутся.

## Особенности

- Сборка не воспроизводимая: `steer-core` и `luci-app-steer` всегда берутся из
  последнего релиза/ветки, tunnelgate — из `dev`, если не закреплён
  `TUNNELGATE_REF`. Две сборки в разное время могут дать разные образы.
- Версия OpenWrt, профиль устройства и список пакетов заданы константами вверху
  `build.sh`.
- Этот репозиторий только собирает образ; сами steer и tunnelgate — отдельные
  проекты со своими лицензиями и документацией (лицензии сторонних компонентов
  входят в образ).

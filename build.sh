#!/usr/bin/env bash
# Сборка образа OpenWrt через Image Builder.
# Скачивает Image Builder нужного релиза, проверяет sha256, распаковывает
# и собирает образ для указанного профиля устройства.

set -euo pipefail

# Image Builder вызывает chown, и в контейнерах/песочницах он может быть
# запрещён. Если доступен user namespace, перезапускаемся в нём: внутри
# uid 0 с правами root, файлы на диске при этом остаются вашими.
# if [[ $EUID -ne 0 && -z "${OPENWRT_IMAGEBUILDER_IN_NS:-}" ]] &&
#    command -v unshare >/dev/null 2>&1 &&
#    unshare -r true 2>/dev/null; then
#     export OPENWRT_IMAGEBUILDER_IN_NS=1
#     exec unshare -r -- "$(readlink -f -- "${BASH_SOURCE[0]}")" "$@"
# fi

# --- Что собираем ---------------------------------------------------------
# Без изменения этих параметров сборка повторяет официальный образ
# для SNR-CPE-ME2-Lite. Свои пакеты дописывайте в PACKAGES.
# steer-core и luci-app-steer скрипт скачивает и добавляет сам.
# Клиент tunnelgate скачивается из GitHub; TUNNELGATE_REF — ветка, тег
# или коммит (по умолчанию dev).
OPENWRT_VERSION=25.12.7
TARGET=ramips
SUBTARGET=mt7621
PROFILE=snr_snr-cpe-me2-lite
PACKAGES="luci luci-ssl luci-app-attendedsysupgrade owut openssh-sftp-server curl jshn"

# --- Пути -----------------------------------------------------------------
REPO_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
DOWNLOADS_DIR="$REPO_DIR/downloads"
BUILDER_NAME="openwrt-imagebuilder-${OPENWRT_VERSION}-${TARGET}-${SUBTARGET}.Linux-x86_64"
BUILDER_DIR="$REPO_DIR/$BUILDER_NAME"
ARCHIVE="$BUILDER_NAME.tar.zst"
BASE_URL="https://downloads.openwrt.org/releases/${OPENWRT_VERSION}/targets/${TARGET}/${SUBTARGET}"
TUNNELGATE_REPO="Ron788/tunnelgate"
TUNNELGATE_REF="${TUNNELGATE_REF:-dev}"
TUNNELGATE_ARCHIVE_URL="https://github.com/${TUNNELGATE_REPO}/archive/${TUNNELGATE_REF}.tar.gz"

die() {
    echo "Ошибка: $*" >&2
    exit 1
}

apk_pkg_name() {
    "$BUILDER_DIR/staging_dir/host/bin/apk" adbdump "$1" | awk '
        $1 == "name:" && !name { name = $2 }
        $1 == "version:" && !version { version = $2 }
        END { print name "-" version ".apk" }'
}

mkdir -p "$DOWNLOADS_DIR"

echo "==> Скачиваю sha256sums"
curl -fsS --retry 3 -o "$DOWNLOADS_DIR/sha256sums" "$BASE_URL/sha256sums"

if [[ -f "$DOWNLOADS_DIR/$ARCHIVE" ]]; then
    echo "==> Архив уже скачан: $ARCHIVE"
else
    echo "==> Скачиваю $ARCHIVE"
    curl -fL --retry 3 -o "$DOWNLOADS_DIR/$ARCHIVE.part" "$BASE_URL/$ARCHIVE"
    mv -- "$DOWNLOADS_DIR/$ARCHIVE.part" "$DOWNLOADS_DIR/$ARCHIVE"
fi

echo "==> Проверяю sha256 архива"
CHECKSUM_LINE="$(grep -F -- " *$ARCHIVE" "$DOWNLOADS_DIR/sha256sums" || true)"
if [[ -z "$CHECKSUM_LINE" ]]; then
    echo "Ошибка: в sha256sums нет строки для $ARCHIVE" >&2
    exit 1
fi
if ! (cd "$DOWNLOADS_DIR" && printf '%s\n' "$CHECKSUM_LINE" | sha256sum -c -); then
    echo "Ошибка: sha256 не совпал. Удалите $DOWNLOADS_DIR/$ARCHIVE и запустите скрипт снова." >&2
    exit 1
fi

STAMP="$BUILDER_DIR/.extracted"
if [[ -f "$STAMP" ]]; then
    echo "==> Image Builder уже распакован: $BUILDER_NAME"
else
    echo "==> Распаковываю Image Builder"
    rm -rf -- "${BUILDER_DIR:?}"
    tar -xf "$DOWNLOADS_DIR/$ARCHIVE" -C "$REPO_DIR"
    touch "$STAMP"
fi

ARCH_PACKAGES="$(grep -m1 '^CONFIG_TARGET_ARCH_PACKAGES=' "$BUILDER_DIR/.config" | cut -d'"' -f2 || true)"
[[ -n "$ARCH_PACKAGES" ]] || die "не удалось определить архитектуру пакетов"

# Makefile Image Builder'а в рецепте image сбрасывает MAKEFLAGS, поэтому
# CONFIG_SIGNATURE_CHECK= с командной строки не доходит до вложенного make:
# там снова читается .config и проверка подписей включается обратно. Патчим
# .config, чтобы отключение действовало на всех уровнях сборки.
sed -i '/^CONFIG_SIGNATURE_CHECK=/d' "$BUILDER_DIR/.config"

echo "==> Скачиваю steer-core"
STEER_CORE_URL="$(curl -fsSL --retry 3 https://api.github.com/repos/splify2/steer/releases/latest \
    | grep -oE 'https://[^"]*/steer-core-[^"]*\.apk' \
    | grep -F "_${ARCH_PACKAGES}.apk" \
    | head -n 1 || true)"
[[ -n "$STEER_CORE_URL" ]] || die "в последнем релизе steer нет пакета для $ARCH_PACKAGES"
STEER_CORE_FILE="${STEER_CORE_URL##*/}"
curl -fsSL --retry 3 -o "$DOWNLOADS_DIR/$STEER_CORE_FILE" "$STEER_CORE_URL"
STEER_CORE_PKG="$(apk_pkg_name "$DOWNLOADS_DIR/$STEER_CORE_FILE")"

echo "==> Скачиваю luci-app-steer"
LUCI_STEER_URL="$(curl -fsSL --retry 3 'https://api.github.com/repos/splify2/releases/contents?ref=steerui-dist' \
    | grep -oE 'https://raw[^"]*luci-app-steer-[^"]*\.apk' \
    | head -n 1 || true)"
[[ -n "$LUCI_STEER_URL" ]] || die "не нашёл пакет luci-app-steer в ветке steerui-dist"
LUCI_STEER_FILE="${LUCI_STEER_URL##*/}"
curl -fsSL --retry 3 -o "$DOWNLOADS_DIR/$LUCI_STEER_FILE" "$LUCI_STEER_URL"
LUCI_STEER_PKG="$(apk_pkg_name "$DOWNLOADS_DIR/$LUCI_STEER_FILE")"

echo "==> Кладу пакеты в Image Builder"
mkdir -p "$BUILDER_DIR/packages"
rm -f "$BUILDER_DIR/packages/steer-core-"*.apk "$BUILDER_DIR/packages/luci-app-steer-"*.apk
cp "$DOWNLOADS_DIR/$STEER_CORE_FILE" "$BUILDER_DIR/packages/$STEER_CORE_PKG"
cp "$DOWNLOADS_DIR/$LUCI_STEER_FILE" "$BUILDER_DIR/packages/$LUCI_STEER_PKG"

# Makefile Builder'а генерирует индекс с подавленными stderr и `|| true`,
# поэтому любая ошибка apk mkndx превращается в отсутствие packages.adb и
# невнятное "no such package" дальше. Генерируем индекс явно, чтобы ошибка
# была видна сразу.
echo "==> Собираю индекс пакетов"
(
    cd "$BUILDER_DIR/packages"
    rm -f packages.adb
    "$BUILDER_DIR/staging_dir/host/bin/apk" mkndx --allow-untrusted \
        --output packages.adb *.apk
)

[[ -f "$REPO_DIR/files/etc/uci-defaults/99-steer-migrate" ]] ||
    die "не найден $REPO_DIR/files/etc/uci-defaults/99-steer-migrate"

echo "==> Готовлю файлы tunnelgate"
echo "    Репозиторий: $TUNNELGATE_REPO @ $TUNNELGATE_REF"
TG_SRC_DIR="$DOWNLOADS_DIR/tunnelgate"
TG_ARCHIVE="$DOWNLOADS_DIR/tunnelgate.tar.gz"
curl -fsSL --retry 3 -o "$TG_ARCHIVE.part" "$TUNNELGATE_ARCHIVE_URL"
mv -- "$TG_ARCHIVE.part" "$TG_ARCHIVE"
rm -rf -- "$TG_SRC_DIR"
mkdir -p "$TG_SRC_DIR"
tar -xzf "$TG_ARCHIVE" -C "$TG_SRC_DIR" --strip-components=1

TG_CLIENT_SRC="$TG_SRC_DIR/client"
for tg_file in install.sh tunnel.sh tunnelgate.init; do
    [[ -f "$TG_CLIENT_SRC/$tg_file" ]] ||
        die "в client/ нет $tg_file (${TUNNELGATE_REPO}@${TUNNELGATE_REF})"
done

TG_INSTANCE=tunnelgate
TG_CONF_DIR="/etc/$TG_INSTANCE"
TG_FILES="$REPO_DIR/files"

# Старые копии от предыдущих сборок не должны попадать в образ.
rm -rf "$TG_FILES$TG_CONF_DIR" \
       "$TG_FILES/etc/init.d/$TG_INSTANCE" \
       "$TG_FILES/etc/rc.d/S95$TG_INSTANCE"

mkdir -p "$TG_FILES$TG_CONF_DIR" "$TG_FILES/etc/init.d" "$TG_FILES/etc/rc.d"

# Весь client/ кладём в образ: отсюда на устройстве можно выполнить
# install.sh без копирования файлов с компьютера.
TG_CLIENT_DST="$TG_FILES/usr/share/tunnelgate"
rm -rf -- "$TG_CLIENT_DST"
mkdir -p "$TG_CLIENT_DST"
cp -a "$TG_CLIENT_SRC/." "$TG_CLIENT_DST/"

install -m 0700 "$TG_CLIENT_SRC/tunnel.sh" "$TG_FILES$TG_CONF_DIR/tunnel.sh"

sed -e "s|@INSTANCE@|$TG_INSTANCE|g" \
    -e "s|@CONFIG_DIR@|$TG_CONF_DIR|g" \
    "$TG_CLIENT_SRC/tunnelgate.init" \
    > "$TG_FILES/etc/init.d/$TG_INSTANCE"
chmod 0755 "$TG_FILES/etc/init.d/$TG_INSTANCE"

ln -sfn "../init.d/$TG_INSTANCE" "$TG_FILES/etc/rc.d/S95$TG_INSTANCE"

# Список сохранения для sysupgrade. Пути должны быть и в работающей
# прошивке, поэтому этот файл — часть образа, а не только инструкция.
cat > "$TG_FILES/etc/sysupgrade.conf" <<'EOF'
# Держим всё, что нужно tunnelgate, при обновлении прошивки.
/etc/tunnelgate
/etc/init.d/tunnelgate
/etc/rc.d/S95tunnelgate
/root/.ssh/known_hosts
EOF

PACKAGES="$PACKAGES steer-core luci-app-steer"
IMAGE_PACKAGES="$PACKAGES"

echo "==> Собираю образ"
echo "    Профиль: $PROFILE"
echo "    Пакеты:  $IMAGE_PACKAGES"
make -C "$BUILDER_DIR" -j"$(nproc)" image \
    PROFILE="$PROFILE" \
    PACKAGES="$IMAGE_PACKAGES" \
    FILES="$REPO_DIR/files"

BIN_DIR="$BUILDER_DIR/bin/targets/${TARGET}/${SUBTARGET}"
echo
echo "==> Готово, образы здесь: $BIN_DIR"
ls -lh "$BIN_DIR"

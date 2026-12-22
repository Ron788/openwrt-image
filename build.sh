#!/usr/bin/env bash
# Сборка прошивки OpenWrt для SNR-CPE-ME2-Lite через Image Builder.

set -euo pipefail

# Настройки образа.
OPENWRT_VERSION=25.12.7
TARGET=ramips
SUBTARGET=mt7621
PROFILE=snr_snr-cpe-me2-lite
PACKAGES=(
    luci luci-ssl
    luci-app-attendedsysupgrade owut
    openssh-sftp-server curl jshn
    steer-core luci-app-steer
)
TUNNELGATE_REPO=Ron788/tunnelgate
TUNNELGATE_REF="${TUNNELGATE_REF:-dev}"

# Пути и адреса загрузок.
REPO_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
DOWNLOADS_DIR="$REPO_DIR/downloads"
FILES_DIR="$REPO_DIR/files"
BUILDER_NAME="openwrt-imagebuilder-${OPENWRT_VERSION}-${TARGET}-${SUBTARGET}.Linux-x86_64"
BUILDER_DIR="$REPO_DIR/$BUILDER_NAME"
BUILDER_ARCHIVE="$BUILDER_NAME.tar.zst"
BASE_URL="https://downloads.openwrt.org/releases/${OPENWRT_VERSION}/targets/${TARGET}/${SUBTARGET}"

step() {
    printf '==> %s\n' "$*"
}

die() {
    printf 'Ошибка: %s\n' "$*" >&2
    exit 1
}

download_file() {
    local url=$1 destination=$2
    shift 2
    curl --fail --location --show-error --retry 3 "$@" --output "$destination.part" "$url"
    mv -- "$destination.part" "$destination"
}

prepare_image_builder() {
    local checksums="$DOWNLOADS_DIR/sha256sums"
    local archive="$DOWNLOADS_DIR/$BUILDER_ARCHIVE"
    local checksum_line stamp="$BUILDER_DIR/.extracted"

    step "Скачиваю sha256sums"
    download_file "$BASE_URL/sha256sums" "$checksums" --silent

    if [[ -f "$archive" ]]; then
        step "Архив уже скачан: $BUILDER_ARCHIVE"
    else
        step "Скачиваю $BUILDER_ARCHIVE"
        download_file "$BASE_URL/$BUILDER_ARCHIVE" "$archive" --progress-bar
    fi

    step "Проверяю SHA-256 архива"
    checksum_line=$(awk -v archive="$BUILDER_ARCHIVE" '
        $2 == "*" archive || $2 == archive { print; exit }
    ' "$checksums")
    [[ -n "$checksum_line" ]] || die "в sha256sums нет строки для $BUILDER_ARCHIVE"
    if ! (cd "$DOWNLOADS_DIR" && printf '%s\n' "$checksum_line" | sha256sum -c -); then
        die "не прошла проверка SHA-256. Удалите $archive и запустите скрипт снова."
    fi

    if [[ -f "$stamp" ]]; then
        step "Image Builder уже распакован: $BUILDER_NAME"
        return
    fi

    step "Распаковываю Image Builder"
    rm -rf -- "${BUILDER_DIR:?}"
    tar -xf "$archive" -C "$REPO_DIR"
    touch "$stamp"
}

apk_pkg_name() {
    "$BUILDER_DIR/staging_dir/host/bin/apk" adbdump "$1" | awk '
        $1 == "name:" && !name { name = $2 }
        $1 == "version:" && !version { version = $2 }
        END { print name "-" version ".apk" }'
}

prepare_steer_packages() {
    local ARCH_PACKAGES STEER_CORE_URL STEER_CORE_FILE STEER_CORE_PKG
    local LUCI_STEER_URL LUCI_STEER_FILE LUCI_STEER_PKG

    ARCH_PACKAGES="$(grep -m1 '^CONFIG_TARGET_ARCH_PACKAGES=' "$BUILDER_DIR/.config" | cut -d'"' -f2 || true)"
    [[ -n "$ARCH_PACKAGES" ]] || die "не удалось определить архитектуру пакетов"

    # Makefile Image Builder'а в рецепте image сбрасывает MAKEFLAGS, поэтому
    # CONFIG_SIGNATURE_CHECK= с командной строки не доходит до вложенного make:
    # там снова читается .config и проверка подписей включается обратно. Патчим
    # .config, чтобы отключение действовало на всех уровнях сборки.
    sed -i '/^CONFIG_SIGNATURE_CHECK=/d' "$BUILDER_DIR/.config"

    step "Скачиваю steer-core"
    STEER_CORE_URL="$(curl -fsSL --retry 3 https://api.github.com/repos/splify2/steer/releases/latest \
        | grep -oE 'https://[^"]*/steer-core-[^"]*\.apk' \
        | grep -F "_${ARCH_PACKAGES}.apk" \
        | head -n 1 || true)"
    [[ -n "$STEER_CORE_URL" ]] || die "в последнем релизе steer нет пакета для $ARCH_PACKAGES"
    STEER_CORE_FILE="${STEER_CORE_URL##*/}"
    curl -fsSL --retry 3 -o "$DOWNLOADS_DIR/$STEER_CORE_FILE" "$STEER_CORE_URL"
    STEER_CORE_PKG="$(apk_pkg_name "$DOWNLOADS_DIR/$STEER_CORE_FILE")"

    step "Скачиваю luci-app-steer"
    LUCI_STEER_URL="$(curl -fsSL --retry 3 'https://api.github.com/repos/splify2/releases/contents?ref=steerui-dist' \
        | grep -oE 'https://raw[^"]*luci-app-steer-[^"]*\.apk' \
        | head -n 1 || true)"
    [[ -n "$LUCI_STEER_URL" ]] || die "не нашёл пакет luci-app-steer в ветке steerui-dist"
    LUCI_STEER_FILE="${LUCI_STEER_URL##*/}"
    curl -fsSL --retry 3 -o "$DOWNLOADS_DIR/$LUCI_STEER_FILE" "$LUCI_STEER_URL"
    LUCI_STEER_PKG="$(apk_pkg_name "$DOWNLOADS_DIR/$LUCI_STEER_FILE")"

    step "Кладу пакеты в Image Builder"
    mkdir -p "$BUILDER_DIR/packages"
    rm -f "$BUILDER_DIR/packages/steer-core-"*.apk "$BUILDER_DIR/packages/luci-app-steer-"*.apk
    cp "$DOWNLOADS_DIR/$STEER_CORE_FILE" "$BUILDER_DIR/packages/$STEER_CORE_PKG"
    cp "$DOWNLOADS_DIR/$LUCI_STEER_FILE" "$BUILDER_DIR/packages/$LUCI_STEER_PKG"

    # Makefile Builder'а генерирует индекс с подавленными stderr и `|| true`,
    # поэтому любая ошибка apk mkndx превращается в отсутствие packages.adb и
    # невнятное "no such package" дальше. Генерируем индекс явно, чтобы ошибка
    # была видна сразу.
    step "Собираю индекс пакетов"
    (
        cd "$BUILDER_DIR/packages"
        rm -f packages.adb
        "$BUILDER_DIR/staging_dir/host/bin/apk" mkndx --allow-untrusted \
            --output packages.adb *.apk
    )
}

prepare_tunnelgate() {
    local archive="$DOWNLOADS_DIR/tunnelgate.tar.gz"
    local src_dir="$DOWNLOADS_DIR/tunnelgate"
    local client_src="$src_dir/client" client_dst="$FILES_DIR/usr/share/tunnelgate"
    local config_dir=/etc/tunnelgate
    local init_script="$FILES_DIR/etc/init.d/tunnelgate"
    local startup_link="$FILES_DIR/etc/rc.d/S95tunnelgate"
    local required_file

    step "Готовлю файлы tunnelgate ($TUNNELGATE_REPO @ $TUNNELGATE_REF)"
    download_file "https://github.com/$TUNNELGATE_REPO/archive/$TUNNELGATE_REF.tar.gz" "$archive" --silent
    rm -rf -- "$src_dir"
    mkdir -p -- "$src_dir"
    tar -xzf "$archive" -C "$src_dir" --strip-components=1

    for required_file in install.sh tunnel.sh tunnelgate.init; do
        [[ -f "$client_src/$required_file" ]] ||
            die "в client/ нет $required_file ($TUNNELGATE_REPO@$TUNNELGATE_REF)"
    done

    # Заменяем только сгенерированные файлы, не затрагивая остальной overlay.
    rm -rf -- "$client_dst" "$FILES_DIR$config_dir" "$init_script" "$startup_link"
    mkdir -p -- "$client_dst" "$FILES_DIR$config_dir" "$FILES_DIR/etc/init.d" "$FILES_DIR/etc/rc.d"

    # Сохраняем весь client/, чтобы install.sh можно было запустить на роутере.
    cp -a -- "$client_src/." "$client_dst/"
    install -m 0700 -- "$client_src/tunnel.sh" "$FILES_DIR$config_dir/tunnel.sh"

    sed -e 's|@INSTANCE@|tunnelgate|g' \
        -e "s|@CONFIG_DIR@|$config_dir|g" \
        "$client_src/tunnelgate.init" > "$init_script"
    chmod 0755 "$init_script"
    ln -sfn -- ../init.d/tunnelgate "$startup_link"
}

build_image() {
    local output_dir="$BUILDER_DIR/bin/targets/$TARGET/$SUBTARGET"
    local image_packages="${PACKAGES[*]}"

    step "Собираю образ"
    printf '    Профиль: %s\n    Пакеты:  %s\n' "$PROFILE" "$image_packages"
    make -C "$BUILDER_DIR" -j"$(nproc)" image \
        PROFILE="$PROFILE" \
        PACKAGES="$image_packages" \
        FILES="$FILES_DIR"

    printf '\n'
    step "Готово, образы здесь: $output_dir"
    ls -lh -- "$output_dir"
}

main() {
    local overlay_file

    for overlay_file in etc/uci-defaults/99-steer-migrate etc/sysupgrade.conf; do
        [[ -f "$FILES_DIR/$overlay_file" ]] || die "не найден $FILES_DIR/$overlay_file"
    done
    mkdir -p -- "$DOWNLOADS_DIR"

    prepare_image_builder
    prepare_steer_packages
    prepare_tunnelgate
    build_image
}

main "$@"

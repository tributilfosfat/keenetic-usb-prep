#!/bin/sh
# Invoked inside Entware via the router SSH management CLI.
set -eu
umask 077
export LC_ALL=C
export PATH=/opt/bin:/opt/sbin:/bin:/sbin:/usr/bin:/usr/sbin

fail() { printf '%s\n' "$1" >&2; exit 1; }

usb_source() {
    device=$(awk '$2 == "/opt" && $3 == "ext4" {print $1; exit}' /proc/mounts)
    [ -n "$device" ] || return 1
    case "$device" in /dev/*) ;; *) return 1 ;; esac
    location=$(readlink -f "/sys/class/block/${device##*/}") || return 1
    case "$location" in */usb[0-9]/* | */usb[0-9][0-9]/*) ;; *) return 1 ;; esac
    [ -d "$location" ] || return 1
    printf '%s\n' "$device"
}

source_device=$(usb_source) || fail 'Нужна флешка с EXT4 и установленным Entware, смонтированная как /opt.'
directory=/opt/etc/keenusb
[ "$(readlink -f /opt/etc)" = /opt/etc ] || fail 'Путь /opt/etc у Entware отличается от ожидаемого. Запись остановлена.'
[ ! -L "$directory" ] || fail 'Каталог черновиков на USB оказался символической ссылкой. Запись остановлена.'
mkdir -p -m 700 "$directory"
chmod 700 "$directory"

temporary=''
cleanup() {
    if [ -n "$temporary" ]; then rm -f "$temporary"; fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

case "${1:-}" in
    profile-stdin)
        [ "$(usb_source)" = "$source_device" ] || fail 'Флешка в /opt сменилась во время подключения.'
        destination=$directory/pending-profile.txt
        temporary=$(mktemp "$directory/.profile.XXXXXX")
        IFS= read -r value <&3 || fail 'Черновик не записан: ссылка не дошла до оболочки Entware.'
        case "$value" in vless://?* | https://?*) ;; *) fail 'Нужна ссылка vless:// или HTTPS-адрес подписки.' ;; esac
        case "$value" in *[[:space:][:cntrl:]]*) fail 'Ссылка должна быть одной строкой.' ;; esac
        [ "${#value}" -le 16384 ] || fail 'Ссылка длиннее допустимого.'
        printf '%s\n' "$value" >"$temporary"
        unset value
        ;;
    routes)
        destination=$directory/pending-routing.json
        temporary=$(mktemp "$directory/.routing.XXXXXX")
        [ -n "${2:-}" ] || fail 'Черновик маршрутов не получен.'
        printf '%s' "$2" | base64 -d >"$temporary" || fail 'Не удалось прочитать черновик маршрутов.'
        [ -s "$temporary" ] || fail 'Получен пустой черновик маршрутов.'
        ;;
    *) fail 'Unknown staging operation.' ;;
esac

chmod 600 "$temporary"
[ "$(usb_source)" = "$source_device" ] || fail 'Флешка в /opt сменилась во время подключения.'
if [ -e "$destination" ] || [ -L "$destination" ]; then
    [ -f "$destination" ] && [ ! -L "$destination" ] || fail 'Unexpected staging target.'
    backup=$(mktemp "$directory/.previous.XXXXXX")
    cp "$destination" "$backup"
    chmod 600 "$backup"
    printf 'Предыдущий черновик сохранён как %s\n' "${backup##*/}"
fi
mv -f "$temporary" "$destination"
temporary=''
printf 'Черновик сохранён на USB в %s. Действующие настройки не менялись.\n' "$destination"
printf 'KEENUSB_DRAFT_SAVED\n'

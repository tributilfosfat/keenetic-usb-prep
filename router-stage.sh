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
[ "$(readlink -f /opt/etc)" = /opt/etc ] || fail 'Unexpected Entware etc path.'
[ ! -L "$directory" ] || fail 'Unexpected profile directory symlink.'
mkdir -p -m 700 "$directory"
chmod 700 "$directory"

temporary=''
tty_state=''
cleanup() {
    if [ -n "$tty_state" ]; then stty "$tty_state" </dev/tty 2>/dev/null || :; fi
    if [ -n "$temporary" ]; then rm -f "$temporary"; fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

case "${1:-}" in
    profile|profile-stdin)
        [ "$(usb_source)" = "$source_device" ] || fail 'The USB mount changed.'
        destination=$directory/pending-profile.txt
        temporary=$(mktemp "$directory/.profile.XXXXXX")
        if [ "$1" = profile-stdin ]; then
            IFS= read -r value <&3 || fail 'Не получена ссылка. Повторите со скрытым вводом после входа по SSH.'
        else
            tty_state=$(stty -g </dev/tty) || fail 'Для скрытого ввода требуется SSH-терминал.'
            printf 'Вставь ссылку VLESS или HTTPS-подписку (скрытый ввод): ' >/dev/tty
            stty -echo </dev/tty
            IFS= read -r value </dev/tty || fail 'Ввод отменён.'
            stty "$tty_state" </dev/tty
            tty_state=''
            printf '\n' >/dev/tty
        fi
        case "$value" in vless://?* | https://?*) ;; *) fail 'Нужна ссылка vless:// или HTTPS-адрес подписки.' ;; esac
        case "$value" in *[[:space:][:cntrl:]]*) fail 'Ссылка должна быть одной строкой.' ;; esac
        [ "${#value}" -le 16384 ] || fail 'Ссылка длиннее допустимого.'
        printf '%s\n' "$value" >"$temporary"
        unset value
        ;;
    routes)
        destination=$directory/pending-routing.json
        temporary=$(mktemp "$directory/.routing.XXXXXX")
        [ -n "${2:-}" ] || fail 'Missing routing draft.'
        printf '%s' "$2" | base64 -d >"$temporary" || fail 'Invalid routing draft encoding.'
        [ -s "$temporary" ] || fail 'Empty routing draft.'
        ;;
    *) fail 'Unknown staging operation.' ;;
esac

chmod 600 "$temporary"
[ "$(usb_source)" = "$source_device" ] || fail 'The USB mount changed.'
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

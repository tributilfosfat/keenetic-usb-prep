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

source_device=$(usb_source) || fail 'Need Entware /opt on a mounted EXT4 USB partition.'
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
    profile)
        [ "$(usb_source)" = "$source_device" ] || fail 'The USB mount changed.'
        destination=$directory/pending-profile.txt
        temporary=$(mktemp "$directory/.profile.XXXXXX")
        tty_state=$(stty -g </dev/tty) || fail 'An SSH terminal is required.'
        printf 'Paste VLESS URI or HTTPS subscription (hidden): ' >/dev/tty
        stty -echo </dev/tty
        IFS= read -r value </dev/tty || fail 'Input cancelled.'
        stty "$tty_state" </dev/tty
        tty_state=''
        printf '\n' >/dev/tty
        case "$value" in vless://?* | https://?*) ;; *) fail 'Unsupported URI prefix.' ;; esac
        case "$value" in *[[:space:][:cntrl:]]*) fail 'A URI must fit on one line.' ;; esac
        [ "${#value}" -le 16384 ] || fail 'The URI exceeds the input limit.'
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
    printf 'Previous draft saved as %s\n' "${backup##*/}"
fi
mv -f "$temporary" "$destination"
temporary=''
printf 'Draft saved in %s. Live settings were not changed.\n' "$destination"

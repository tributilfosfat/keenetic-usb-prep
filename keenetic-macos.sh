#!/bin/bash
set -u
umask 077
root=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd) || exit 1
state=${XDG_CONFIG_HOME:-$HOME/.config}/keenetic-usb-prep

route() {
    "$root/bin/routeedit" --state "$state/routes.json" --base "$root/routes-default.json" "$@"
}

check_profile() {
    local value status
    printf 'Ссылка VLESS или HTTPS-подписка (скрытый ввод): ' >&2
    IFS= read -rs value || return 1
    printf '\n' >&2
    printf '%s\n' "$value" | "$root/bin/profilecheck" "$@"
    status=${PIPESTATUS[1]}
    unset value
    return "$status"
}

send_draft() {
    local operation=$1 host port user payload command routing
    read -r -p 'Адрес роутера [192.168.1.1]: ' host || return 1
    read -r -p 'Порт SSH [22]: ' port || return 1
    read -r -p 'Логин SSH [admin]: ' user || return 1
    host=${host:-192.168.1.1}; port=${port:-22}; user=${user:-admin}
    if ! [[ $host =~ ^[A-Za-z0-9][A-Za-z0-9.-]*$ && $user =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ && $port =~ ^[0-9]{1,5}$ ]] ||
        ((10#$port < 1 || 10#$port > 65535)); then
        printf 'Проверь адрес, имя пользователя и порт SSH.\n' >&2
        return 1
    fi
    payload=$(/usr/bin/base64 < "$root/router-stage.sh" | tr -d '\r\n') || return 1
    if [[ $operation == routes ]]; then
        routing=$(route export) || return 1
        routing=$(printf '%s' "$routing" | /usr/bin/base64 | tr -d '\r\n') || return 1
    else
        routing=''
    fi
    command="exec /opt/bin/sh -c \"printf '%s' '$payload' | base64 -d | /opt/bin/sh -s -- '$operation' '$routing'\""
    /usr/bin/ssh -tt -F none -p "$port" -o StrictHostKeyChecking=ask -o UpdateHostKeys=no \
        -o PubkeyAuthentication=no -o PreferredAuthentications=keyboard-interactive,password \
        -o NumberOfPasswordPrompts=1 -o ConnectTimeout=8 "$user@$host" "$command"
}

if [[ ${1:-} == --prepare ]]; then
    shift
    exec "$root/prepare-macos.sh" "$@"
fi
if [[ ! -x $root/bin/profilecheck || ! -x $root/bin/routeedit ]]; then
    printf 'Требуется пакет для macOS с bin/profilecheck и bin/routeedit. Для подготовки USB из исходников используй --prepare.\n' >&2
    exit 1
fi
if [[ ! -t 0 ]]; then printf 'Запусти скачанный файл в терминале.\n' >&2; exit 1; fi

while :; do
    printf '\n1  Подготовить флешку\n2  Проверить формат ключа или подписки\n3  Проверить подключение через VLESS\n4  Сохранить ключ или подписку по SSH\n5  Показать маршруты\n6  Добавить маршрут\n7  Удалить маршрут\n8  Подготовить маршруты к установке по SSH\n9  Проверить и установить зависимости USB\n0  Выйти\n'
    read -r -p 'Выбор: ' choice || exit 0
    case "$choice" in
        1) "$root/prepare-macos.sh" ;;
        2) check_profile --syntax-only ;;
        3) check_profile ;;
        4) send_draft profile ;;
        5) route show ;;
        6) read -r -p 'ID, direct|proxy и условие (например example direct domain:example.org): ' input || continue
           read -r rule_id target match extra <<<"$input"
           [[ -z $extra ]] && route add "$rule_id" "$target" "$match" ;;
        7) read -r -p 'ID изменяемого правила: ' rule_id && route remove "$rule_id" ;;
        8) send_draft routes ;;
        9) "$root/prepare-macos.sh" --dependencies ;;
        0) exit 0 ;;
        *) printf 'Выбери пункт из меню.\n' ;;
    esac
done

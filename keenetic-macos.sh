#!/bin/bash
set -u
umask 077
root=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd) || exit 1
state=${XDG_CONFIG_HOME:-$HOME/.config}/keenetic-usb-prep
saved_profile=''
router_host=192.168.1.1
router_port=22
router_user=admin

route() {
    "$root/bin/routeedit" --state "$state/routes.json" --base "$root/routes-default.json" "$@"
}

check_profile() {
    local value='' answer status
    if [[ -n $saved_profile ]]; then
        printf '1  Использовать уже введённую ссылку\n2  Вставить другую\n0  Назад\n'
        read -r -p 'Выбор: ' answer || return 0
        case "$answer" in 1) value=$saved_profile ;; 2) ;; *) return 0 ;; esac
    fi
    if [[ -z $value ]]; then
        printf 'Вставь ссылку VLESS или HTTPS-подписку (скрытый ввод, Enter без ссылки — назад): ' >&2
        IFS= read -rs value || return 1
        printf '\n' >&2
        [[ -n $value ]] || return 0
    fi
    printf '%s\n' "$value" | "$root/bin/profilecheck" --syntax-only
    status=${PIPESTATUS[1]}
    if ((status != 0)); then return "$status"; fi
    saved_profile=$value
    printf 'Ссылка сохранена только в памяти этого сеанса.\n'
    printf '1  Проверить соединение через VLESS\n0  Вернуться в меню\n'
    printf 'При необходимости мастер временно скачает Xray.\n'
    read -r -p 'Выбор: ' answer || return 0
    [[ $answer == 1 ]] || return 0
    printf '%s\n' "$value" | "$root/bin/profilecheck"
    return "${PIPESTATUS[1]}"
}

send_draft() {
    local operation=$1 host port user payload command routing option tty_flag=-tt status
    local ssh_args
    read -r -p "Адрес роутера [$router_host]: " host || return 1
    host=${host:-$router_host}
    if ! [[ $host =~ ^[A-Za-z0-9][A-Za-z0-9.-]*$ ]]; then printf 'Введи адрес или имя роутера.\n' >&2; return 1; fi
    while :; do
        read -r -p "Порт SSH [$router_port], 0 — назад: " port || return 0
        port=${port:-$router_port}
        [[ $port != 0 ]] || return 0
        if ! [[ $port =~ ^[0-9]{1,5}$ ]] || ((10#$port < 1 || 10#$port > 65535)); then
            printf 'Введите номер порта от 1 до 65535.\n' >&2; continue
        fi
        if /usr/bin/nc -z -G 3 "$host" "$port" >/dev/null 2>&1; then break; fi
        printf 'На %s:%s соединение не открылось, поэтому пароля ещё не будет. Сверь порт SSH в настройках роутера или введи 0.\n' "$host" "$port" >&2
    done
    read -r -p "Логин SSH [$router_user]: " user || return 1
    user=${user:-$router_user}
    if ! [[ $user =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]]; then printf 'Проверь имя пользователя SSH.\n' >&2; return 1; fi
    router_host=$host; router_port=$port; router_user=$user
    if [[ $operation == profile && -n $saved_profile ]]; then
        printf '1  Передать уже введённую ссылку\n2  Вставить другую после входа\n0  Назад\n'
        read -r -p 'Выбор: ' option || return 0
        case "$option" in 1) operation=profile-stdin; tty_flag=-T ;; 2) ;; *) return 0 ;; esac
    fi
    payload=$(/usr/bin/base64 < "$root/router-stage.sh" | tr -d '\r\n') || return 1
    if [[ $operation == routes ]]; then
        routing=$(route export) || return 1
        routing=$(printf '%s' "$routing" | /usr/bin/base64 | tr -d '\r\n') || return 1
    else
        routing=''
    fi
    command="exec /opt/bin/sh -c \"exec 3<&0; printf '%s' '$payload' | base64 -d | /opt/bin/sh -s -- '$operation' '$routing'\""
    ssh_args=("$tty_flag" -F none -p "$port" -o StrictHostKeyChecking=ask -o UpdateHostKeys=no
        -o PubkeyAuthentication=no -o PreferredAuthentications=keyboard-interactive,password
        -o NumberOfPasswordPrompts=1 -o ConnectTimeout=8 "$user@$host" "$command")
    printf 'Подключаюсь к %s:%s. Если SSH попросит пароль, ввод будет скрыт.\n' "$host" "$port"
    if [[ $operation == profile-stdin ]]; then
        printf '%s\n' "$saved_profile" | /usr/bin/ssh "${ssh_args[@]}"
        status=${PIPESTATUS[1]}
    else
        /usr/bin/ssh "${ssh_args[@]}"
        status=$?
    fi
    if ((status != 0)); then
        printf 'Черновик не подтверждён. Проверь сообщение SSH выше и наличие Entware на флешке.\n' >&2
        if [[ $operation == profile-stdin ]]; then
            printf 'Если роутер не принял передачу через SSH, повтори с вариантом «Вставить другую после входа».\n' >&2
        fi
    fi
    return "$status"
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
    printf '\n1  Проверить и установить зависимости USB\n2  Подготовить флешку\n3  Проверить ключ VLESS или подписку\n4  Сохранить ключ или подписку по SSH\n5  Показать маршруты\n6  Добавить маршрут\n7  Удалить маршрут\n8  Сохранить черновик маршрутов по SSH\n0  Выйти\n'
    read -r -p 'Выбор: ' choice || exit 0
    case "$choice" in
        1) "$root/prepare-macos.sh" --dependencies ;;
        2) "$root/prepare-macos.sh" ;;
        3) check_profile ;;
        4) send_draft profile ;;
        5) route show ;;
        6) route add-menu ;;
        7) route remove-menu ;;
        8) send_draft routes ;;
        0) exit 0 ;;
        *) printf 'Выбери пункт из меню.\n' ;;
    esac
done

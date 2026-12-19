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

read_profile() {
    local answer
    profile_value=''
    if [[ -n $saved_profile ]]; then
        printf '1  Использовать уже введённую ссылку\n2  Вставить другую\n0  Назад\n'
        read -r -p 'Выбор: ' answer || return 1
        case "$answer" in 1) profile_value=$saved_profile; return 0 ;; 2) ;; *) return 1 ;; esac
    fi
    IFS= read -r -p 'Вставь ссылку VLESS или HTTPS-подписку (пустой Enter — назад): ' profile_value &&
        [[ -n $profile_value ]]
}

check_profile() {
    local profile_value status
    read_profile || return 0
    printf 'Проверяю формат, затем автоматически проверю соединение с этого компьютера. Ctrl+C — прервать проверку.\n'
    printf '%s\n' "$profile_value" | "$root/bin/profilecheck"
    status=${PIPESTATUS[1]}
    if ((status == 0 || status == 1)); then saved_profile=$profile_value; fi
    return "$status"
}

show_xray() {
    local installed brew_binaries brew='' answer
    installed=$(command -v xray || true)
    if [[ -n $installed ]]; then
        printf 'Xray из PATH: %s\n' "$installed"
    else
        printf 'Xray в PATH не найден.\n'
    fi
    printf 'Мастер скачивает свою копию во временную папку и удаляет её после проверки.\n'
    brew=$(command -v brew || true)
    if [[ -z $brew ]]; then
        for brew_binaries in /opt/homebrew/bin/brew /usr/local/bin/brew; do
            if [[ -x $brew_binaries ]]; then brew=$brew_binaries; break; fi
        done
    fi
    if [[ -n $brew ]] && HOMEBREW_NO_AUTO_UPDATE=1 "$brew" list --formula --versions xray 2>/dev/null; then
        printf 'Homebrew нашёл установленную формулу xray. Она может использоваться другими программами.\n'
        read -r -p '1 — удалить xray через Homebrew, 0 — назад: ' answer || return 0
        if [[ $answer == 1 ]]; then HOMEBREW_NO_AUTO_UPDATE=1 "$brew" uninstall --formula xray; fi
    elif [[ -n $installed ]]; then
        printf 'Этот Xray установлен отдельно. Для удаления используй тот же способ, которым его установили.\n'
    else
        printf 'Постоянной копии в PATH или Homebrew нет, удалять нечего.\n'
    fi
}

export_routes() {
    local destination
    mkdir -p "$state" || return 1
    destination=$(/usr/bin/mktemp "$state/routing-draft.XXXXXXXX") || return 1
    if route export >"$destination" && /bin/mv -- "$destination" "$destination.json"; then
        printf 'Черновик Xray сохранён на компьютере:\n%s.json\n' "$destination"
    else
        /bin/rm -f -- "$destination"
        printf 'Не удалось сохранить черновик на компьютере.\n' >&2
        return 1
    fi
}

share_routes() {
    local answer
    printf '1  Сохранить JSON на компьютере\n2  Отправить черновик на флешку роутера по SSH\n0  Назад\n'
    read -r -p 'Выбор: ' answer || return 0
    case "$answer" in 1) export_routes ;; 2) send_draft routes ;; esac
}

report_ssh_stage() {
    local line failure='' saved=0
    while IFS= read -r line || [[ -n $line ]]; do
        line=${line%$'\r'}
        case "$line" in
            KEENUSB_DRAFT_SAVED) saved=1; continue ;;
            *'/opt/bin/sh'*'executable not found'*|*'/opt/bin/sh'*'No such file'*) failure=entware ;;
            *'Host key verification failed'*|*'REMOTE HOST IDENTIFICATION HAS CHANGED'*) failure=host ;;
            *'Permission denied'*) failure=auth ;;
        esac
        printf '%s\n' "$line"
    done
    if ((saved)); then return 0; fi
    case "$failure" in
        entware) printf 'Пароль принят. Черновик не записан: роутер не нашёл /opt/bin/sh. Подключи EXT4-флешку с Entware и проверь, что она выбрана в веб-интерфейсе «Менеджер пакетов OPKG».\n' >&2 ;;
        host) printf 'SSH остановился на проверке ключа роутера. Сверь отпечаток ключа.\n' >&2 ;;
        auth) printf 'SSH сообщил об отказе в доступе. Проверь учётную запись и сообщение выше.\n' >&2 ;;
        *) printf 'Сохранение не подтверждено. Прочитай сообщение роутера выше. Для отправки нужна EXT4-флешка с работающим Entware.\n' >&2 ;;
    esac
    return 1
}

send_draft() {
    local operation=$1 host port user payload command routing profile_value tty_flag=-tt
    local ssh_args
    printf 'Этот шаг записывает черновик на USB. Сначала вставь EXT4-флешку с Entware и выбери её в «Менеджере пакетов OPKG».\n'
    printf 'Введи адрес и SSH-порт роутера. Пустой Enter принимает значение в скобках.\n'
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
    payload=$(/usr/bin/base64 < "$root/router-stage.sh" | tr -d '\r\n') || return 1
    if [[ $operation == routes ]]; then
        routing=$(route export) || return 1
        routing=$(printf '%s' "$routing" | /usr/bin/base64 | tr -d '\r\n') || return 1
    else
        read_profile || return 0
        operation=profile-stdin
        tty_flag=-T
        routing=''
    fi
    command="exec /opt/bin/sh -c \"exec 3<&0; printf '%s' '$payload' | base64 -d | /opt/bin/sh -s -- '$operation' '$routing'\""
    ssh_args=("$tty_flag" -F none -p "$port" -o StrictHostKeyChecking=ask -o UpdateHostKeys=no
        -o PubkeyAuthentication=no -o PreferredAuthentications=keyboard-interactive,password
        -o NumberOfPasswordPrompts=1 -o ConnectTimeout=8 "$user@$host" "$command")
    printf 'Подключаюсь к %s:%s. Если SSH попросит пароль, ввод будет скрыт.\n' "$host" "$port"
    if [[ $operation == profile-stdin ]]; then
        printf '%s\n' "$profile_value" | /usr/bin/ssh "${ssh_args[@]}" 2>&1 | report_ssh_stage
    else
        /usr/bin/ssh "${ssh_args[@]}" 2>&1 | report_ssh_stage
    fi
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
    printf '\n1  Проверить и установить зависимости USB\n2  Подготовить флешку\n3  Проверить ключ VLESS или подписку\n4  Отправить ключ или подписку на USB роутера\n5  Показать маршруты\n6  Добавить маршрут\n7  Удалить маршрут\n8  Сохранить черновик маршрутов (компьютер или USB роутера)\n9  Изменить существующий маршрут\n10  Проверить наличие Xray на компьютере\n0  Выйти\n'
    read -r -p 'Выбор: ' choice || exit 0
    case "$choice" in
        1) "$root/prepare-macos.sh" --dependencies ;;
        2) "$root/prepare-macos.sh" ;;
        3) check_profile ;;
        4) send_draft profile ;;
        5) route show ;;
        6) route add-menu ;;
        7) route remove-menu ;;
        8) share_routes ;;
        9) route edit-menu ;;
        10) show_xray ;;
        0) exit 0 ;;
        *) printf 'Выбери пункт из меню.\n' ;;
    esac
done

#!/bin/bash
# Штатный diskutil(8): partitionDisk, MBRFormat, явные типы %...% и %noformat%.
# Darwin IOFDiskPartitionScheme.h: типу MBR 0x83 соответствует имя Linux.
# e2fsprogs mke2fs(8), mke2fs.conf(5), dumpe2fs(8), e2fsck(8).
set -euo pipefail
export LC_ALL=C
umask 077

DISKUTIL=/usr/sbin/diskutil
PLISTBUDDY=/usr/libexec/PlistBuddy
SUDO=/usr/bin/sudo
LABEL=KEENUSB
FS_BLOCK_SIZE=4096

usage() {
    cat <<'HELP'
Использование
  ./prepare-macos.sh --list
  ./prepare-macos.sh --preview [/dev/diskN]
  ./prepare-macos.sh --dependencies
  ./prepare-macos.sh [/dev/diskN]

Внешняя физическая USB-флешка будет переразмечена целиком и получит один
раздел MBR 0x83 с EXT4 и меткой KEENUSB. Все данные на ней будут потеряны.
Без аргумента скрипт покажет имена томов и попросит выбрать флешку по номеру.
Для начала записи введите erase, для отмены — 0. Запускайте без sudo.
Мастер проверит Homebrew и e2fsprogs и предложит установить недостающее.
Режим --dependencies проверяет инструменты без выбора и записи USB.
HELP
}

die() {
    printf 'Ошибка. %s\n' "$*" >&2
    exit 1
}

plist_value() {
    "$PLISTBUDDY" -c "Print :$2" "$1" 2>/dev/null
}

is_whole_disk_name() {
    [[ $1 =~ ^disk[0-9]+$ ]]
}

read_disk_info() {
    local disk=$1 result=$2
    "$DISKUTIL" info -plist "$disk" > "$result" && /usr/bin/plutil -lint -s "$result"
}

is_usb_whole_disk() {
    local disk=$1 info=$2
    [[ $(plist_value "$info" DeviceIdentifier) == "$disk" &&
       $(plist_value "$info" DeviceNode) == "/dev/$disk" &&
       $(plist_value "$info" WholeDisk) == true &&
       $(plist_value "$info" Internal) == false &&
       $(plist_value "$info" VirtualOrPhysical) == Physical &&
       $(plist_value "$info" BusProtocol) == USB &&
       $(plist_value "$info" WritableMedia) == true &&
       -b /dev/$disk && -c /dev/r$disk ]]
}

# BSD Name identifies the IOMedia entry below the USB device. Use its USB
# serial when present and also remember the ID of this attachment in IOKit.
usb_registry_identity() {
    /usr/sbin/ioreg -p IOService -r -c IOUSBHostDevice -l -w0 2>/dev/null |
        /usr/bin/awk -v disk="$1" '
            match($0, /\+-o /) {
                depth = RSTART
                if ($0 ~ /<class IOUSBHostDevice,/ && match($0, /id 0x[[:xdigit:]]+/)) {
                    usb_depth = depth
                    id = substr($0, RSTART + 3, RLENGTH - 3)
                    serial = ""
                } else if (depth <= usb_depth) {
                    usb_depth = 0
                    id = ""
                    serial = ""
                }
            }
            usb_depth && depth == usb_depth && /"USB Serial Number" = "/ {
                serial = $0
                sub(/^.*"USB Serial Number" = "/, "", serial)
                sub(/"[[:space:]]*$/, "", serial)
            }
            usb_depth && $0 ~ ("\"BSD Name\" = \"" disk "\"[[:space:]]*$") {
                if (found && entry != id) ambiguous = 1
                entry = id
                value = serial
                found = 1
            }
            END { if (found && !ambiguous) printf "%s\t%s\n", entry, value }
        '
}

target_snapshot() {
    local disk=$1 info=$2 key registry serial='' registry_id=''
    read_disk_info "$disk" "$info" || return 1
    is_usb_whole_disk "$disk" "$info" || return 1
    current_size=$(plist_value "$info" TotalSize) || return 1
    current_sector_size=$(plist_value "$info" DeviceBlockSize) || return 1
    current_path=$(plist_value "$info" DeviceTreePath || true)
    current_name=$(plist_value "$info" MediaName || true)

    for key in DeviceSerialNumber MediaSerialNumber DiskSerialNumber SerialNumber; do
        serial=$(plist_value "$info" "$key" || true)
        [[ -z $serial || $serial =~ ^0+$ ]] || break
    done
    registry=$(usb_registry_identity "$disk" || true)
    if [[ -n $registry ]]; then
        registry_id=${registry%%$'\t'*}
        [[ -n $serial && ! $serial =~ ^0+$ ]] || serial=${registry#*$'\t'}
    fi
    [[ $serial =~ ^0+$ ]] && serial=''
    [[ -n $serial || -n $current_path ]] || return 1
    current_serial=$serial
    # Protocol and device node are checked by is_usb_whole_disk for every snapshot.
    printf -v current_signature '%q ' "$disk" "$current_size" "$current_sector_size" \
        "$current_path" "$current_name" "$current_serial" "$registry_id"
}

assert_not_startup_disk() {
    local container root_parent physical_store index=0
    read_disk_info / "$work_dir/root.plist" || die 'Не удалось определить загрузочный диск Mac.'
    container=$(plist_value "$work_dir/root.plist" APFSContainerReference || true)
    if [[ -z $container ]]; then
        root_parent=$(plist_value "$work_dir/root.plist" ParentWholeDisk) || die 'Не удалось определить физический носитель корня macOS.'
        is_whole_disk_name "$root_parent" || die 'Не удалось подтвердить физический носитель корня macOS.'
        [[ $root_parent != "$disk" ]] || die 'Выбран загрузочный диск Mac.'
        return
    fi

    is_whole_disk_name "$container" || die 'Не удалось определить контейнер APFS корня macOS.'
    read_disk_info "$container" "$work_dir/root-apfs.plist" || die 'Не удалось прочитать контейнер APFS корня macOS.'
    while physical_store=$(plist_value "$work_dir/root-apfs.plist" "APFSPhysicalStores:$index:APFSPhysicalStore"); do
        [[ $physical_store =~ ^disk[0-9]+(s[0-9]+)?$ ]] || die 'Не удалось подтвердить физический носитель APFS.'
        root_parent=${physical_store%%s[0-9]*}
        [[ $root_parent != "$disk" ]] || die 'Выбран физический носитель загрузочного контейнера APFS.'
        index=$((index + 1))
    done
    ((index > 0)) || die 'Не удалось определить физический носитель загрузочного контейнера APFS.'
}

assert_same_target() {
    assert_not_startup_disk
    target_snapshot "$disk" "$work_dir/current.plist" || die 'Выбранный носитель исчез или больше не проходит проверку.'
    [[ $current_signature == "$fingerprint" ]] || die 'Идентификаторы носителя изменились. Запустите проверку заново.'
}

apfs_volume_names() {
    local container=$1 index=0 volume
    is_whole_disk_name "$container" || return 0
    "$DISKUTIL" apfs list -plist "$container" > "$work_dir/apfs-names.plist" 2>/dev/null || return 0
    [[ $(plist_value "$work_dir/apfs-names.plist" Containers:0:ContainerReference) == "$container" ]] || return 0
    while volume=$(plist_value "$work_dir/apfs-names.plist" "Containers:0:Volumes:$index:Name"); do
        printf '%s\n' "$volume"
        index=$((index + 1))
    done
}

usb_volume_names() {
    local usb=$1 layout=$2 index=0 entry root='' part volume container
    while entry=$(plist_value "$layout" "AllDisksAndPartitions:$index:DeviceIdentifier"); do
        if [[ $entry == "$usb" ]]; then
            root="AllDisksAndPartitions:$index"
            break
        fi
        index=$((index + 1))
    done
    [[ -n $root ]] || return 0
    plist_value "$layout" "$root:VolumeName" || true
    index=0
    while part=$(plist_value "$layout" "$root:Partitions:$index:DeviceIdentifier"); do
        entry="$root:Partitions:$index"
        index=$((index + 1))
        [[ $part =~ ^${usb}s[0-9]+$ ]] || continue
        volume=$(plist_value "$layout" "$entry:VolumeName" || true)
        if [[ -z $volume ]] && read_disk_info "$part" "$work_dir/volume-info.plist"; then
            volume=$(plist_value "$work_dir/volume-info.plist" VolumeName || true)
        fi
        printf '%s\n' "$volume"
        container=$(plist_value "$layout" "$entry:APFSContainerReference" || true)
        if [[ -n $container ]]; then apfs_volume_names "$container"; fi
    done
}

usb_title() {
    local usb=$1 layout=$2 model=$3 size=$4 names amount
    names=$(usb_volume_names "$usb" "$layout" | /usr/bin/awk '
        { gsub(/[[:cntrl:]]/, ""); gsub(/^[ ]+|[ ]+$/, "") }
        NF && !seen[$0]++ { printf "%s«%s»", sep, $0; sep=", " }
    ')
    model=$(printf '%s' "$model" | /usr/bin/tr -d '[:cntrl:]')
    amount=$(/usr/bin/awk -v bytes="$size" 'BEGIN {
        if (bytes >= 1000000000) printf "%.1f ГБ", bytes / 1000000000
        else printf "%.0f МБ", bytes / 1000000
    }')
    if [[ -n $names && -n $model ]]; then
        printf '%s — %s (%s)' "$names" "$amount" "$model"
    else
        printf '%s — %s' "${names:-${model:-USB-накопитель}}" "$amount"
    fi
}

list_usb_disks() {
    local candidate index=0
    listed_count=0
    listed_disks=()
    listed_signatures=()
    listed_titles=()
    "$DISKUTIL" list -plist external physical > "$work_dir/list.plist" || die 'Не удалось получить список дисков. Запустите скрипт в Терминале macOS.'
    while candidate=$(plist_value "$work_dir/list.plist" "WholeDisks:$index"); do
        index=$((index + 1))
        is_whole_disk_name "$candidate" || continue
        target_snapshot "$candidate" "$work_dir/candidate.plist" || continue
        listed_count=$((listed_count + 1))
        listed_disks[$listed_count]=$candidate
        listed_signatures[$listed_count]=$current_signature
        listed_titles[$listed_count]=$(usb_title "$candidate" "$work_dir/list.plist" "$current_name" "$current_size")
        printf '  %s  %s\n' "$listed_count" "${listed_titles[$listed_count]}"
    done
    ((listed_count > 0)) || die 'Не найдено доступных для записи внешних физических USB-дисков.'
}

find_tool() {
    local prefix=$1 name=$2 path
    for path in "$prefix/sbin/$name" "$prefix/bin/$name"; do
        if [[ -x $path ]]; then
            printf '%s\n' "$path"
            return 0
        fi
    done
    return 1
}

locate_homebrew() {
    local candidate native
    case "$(/usr/bin/uname -m)" in
        arm64) native=/opt/homebrew/bin/brew ;;
        *) native=/usr/local/bin/brew ;;
    esac
    for candidate in "$native" "$(type -P brew || true)" /opt/homebrew/bin/brew /usr/local/bin/brew; do
        if [[ $candidate == /* && -x $candidate ]]; then
            brew=$candidate
            return 0
        fi
    done
    return 1
}

run_brew() {
    /usr/bin/env LC_ALL=en_US.UTF-8 HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_CLEANUP=1 \
        HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK=1 HOMEBREW_NO_INSTALL_UPGRADE=1 "$brew" "$@"
}

ask_install() {
    local answer
    [[ -t 0 ]] || return 1
    printf '\n%s\n' "$1"
    while :; do
        printf '1 — продолжить, 0 — назад: '
        read -r answer || return 1
        case "$answer" in
            1) return 0 ;;
            0|'') return 1 ;;
            *) printf 'Введите 1 или 0.\n' ;;
        esac
    done
}

install_homebrew() {
    local installer="$work_dir/homebrew-install.sh"
    local url=https://raw.githubusercontent.com/Homebrew/install/6e00322e1cb8d4a9f048a35857771ab8a3f4eb00/install.sh
    local checksum=1a3e980f037257256f665a6dd3a67091d6f760e62459ea73c1bbd2e454c6530b
    /usr/bin/curl -q -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 10 --max-time 120 \
        "$url" -o "$installer" || return 1
    (cd "$work_dir" && printf '%s  %s\n' "$checksum" homebrew-install.sh | /usr/bin/shasum -a 256 -c -) || return 1
    /usr/bin/env -u NONINTERACTIVE -u CI LC_ALL=en_US.UTF-8 /bin/bash "$installer"
}

find_format_tools() {
    local prefix
    prefix=$(run_brew --prefix e2fsprogs 2>/dev/null) || return 1
    [[ $prefix == /* ]] && mkfs=$(find_tool "$prefix" mke2fs) &&
        fsck=$(find_tool "$prefix" e2fsck) && dumpfs=$(find_tool "$prefix" dumpe2fs)
}

ensure_format_dependencies() {
    local action installed
    printf '\nШаг 1 из 3. Проверка Homebrew.\n'
    until locate_homebrew; do
        printf 'Homebrew пока отсутствует. Это менеджер пакетов, через который устанавливаются инструменты EXT4.\n'
        printf 'Официальный установщик может запросить пароль администратора и установить инструменты Apple.\n'
        ask_install 'Установить Homebrew?' || return 1
        if ! install_homebrew; then
            printf 'Установка Homebrew не завершилась. Можно повторить или вернуться в меню.\n' >&2
        fi
    done
    printf 'Homebrew найден.\n\nШаг 2 из 3. Проверка e2fsprogs.\n'
    while :; do
        if find_format_tools; then
            printf 'Инструменты EXT4 найдены.\n\nШаг 3 из 3. Проверка EXT4 на временном файле.\n'
            if probe_formatter; then
                printf 'Проверка пройдена. Инструменты для подготовки USB готовы.\n'
                return 0
            fi
            printf 'Проверка EXT4 не прошла. Можно попробовать переустановить e2fsprogs.\n' >&2
        else
            printf 'Для EXT4 нужны утилиты из пакета e2fsprogs.\n'
        fi
        installed=$(run_brew list --versions e2fsprogs 2>/dev/null || true)
        if [[ -n $installed ]]; then
            action=reinstall
            ask_install 'Переустановить e2fsprogs через Homebrew?' || return 1
        else
            action=install
            ask_install 'Установить e2fsprogs через Homebrew?' || return 1
        fi
        printf 'Homebrew выполнит установку. Это может занять несколько минут.\n'
        if ! run_brew "$action" --formula e2fsprogs; then
            printf 'Homebrew завершил установку с ошибкой. Можно повторить или вернуться в меню.\n' >&2
        fi
    done
}

verify_ext4_header() {
    local expected_blocks=$1 header=$2 features label block_size blocks
    label=$(/usr/bin/awk -F ': *' '$1 == "Filesystem volume name" { print $2 }' "$header")
    features=$(/usr/bin/awk -F ': *' '$1 == "Filesystem features" { print $2 }' "$header")
    block_size=$(/usr/bin/awk -F ': *' '$1 == "Block size" { print $2 }' "$header")
    blocks=$(/usr/bin/awk -F ': *' '$1 == "Block count" { print $2 }' "$header")
    fs_uuid=$(/usr/bin/awk -F ': *' '$1 == "Filesystem UUID" { print $2 }' "$header")
    [[ $label == "$LABEL" && $block_size == "$FS_BLOCK_SIZE" && $blocks =~ ^[1-9][0-9]*$ &&
       $fs_uuid =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ &&
       $fs_uuid != 00000000-0000-0000-0000-000000000000 &&
       " $features " == *' has_journal '* && " $features " == *' extent '* &&
       " $features " != *' 64bit '* && " $features " != *' metadata_csum '* &&
       " $features " != *' metadata_csum_seed '* && " $features " != *' orphan_file '* ]] || return 1
    # e2fsprogs may omit a final block group too small to hold its metadata.
    ((blocks <= expected_blocks && expected_blocks - blocks < 32768))
}

probe_formatter() {
    # A fixed profile avoids adopting feature flags from a newer Homebrew release.
    cat > "$work_dir/mke2fs.conf" <<'PROFILE' || return 1
[defaults]
    base_features = sparse_super,large_file,filetype,resize_inode,dir_index,ext_attr
    blocksize = 4096
    inode_size = 256
    inode_ratio = 16384
[fs_types]
    ext4 = {
        features = has_journal,extent,huge_file,flex_bg,dir_nlink,extra_isize
    }
PROFILE
    format_options=(-F -t ext4 -T default -b "$FS_BLOCK_SIZE" -L "$LABEL" -U random -m 0 -E nodiscard)
    /bin/rm -f -- "$work_dir/check.img" || return 1
    /usr/sbin/mkfile -n 16m "$work_dir/check.img" || return 1
    /usr/bin/env MKE2FS_CONFIG="$work_dir/mke2fs.conf" "$mkfs" -q "${format_options[@]}" "$work_dir/check.img" 4096 &&
        "$fsck" -f -n "$work_dir/check.img" > /dev/null &&
        "$dumpfs" -h "$work_dir/check.img" > "$work_dir/check.ext4" &&
        verify_ext4_header 4096 "$work_dir/check.ext4"
}

read_target_partition() {
    local partition_info="$work_dir/partition.plist" mbr_geometry
    local mbr_start mbr_count partition_offset mounts

    "$DISKUTIL" list -plist "$disk" > "$work_dir/layout.plist" || die 'Не удалось прочитать новую таблицу разделов.'
    [[ $(plist_value "$work_dir/layout.plist" AllDisksAndPartitions:0:DeviceIdentifier) == "$disk" &&
       $(plist_value "$work_dir/layout.plist" AllDisksAndPartitions:0:Content) == FDisk_partition_scheme &&
       $(plist_value "$work_dir/layout.plist" AllDisksAndPartitions:0:Partitions:0:Content) == Linux ]] ||
        die 'macOS не видит ожидаемую разметку MBR с разделом Linux.'
    if plist_value "$work_dir/layout.plist" AllDisksAndPartitions:0:Partitions:1 > /dev/null; then
        die 'В новой таблице больше одного раздела.'
    fi
    partition=$(plist_value "$work_dir/layout.plist" AllDisksAndPartitions:0:Partitions:0:DeviceIdentifier) || die 'Не удалось определить имя раздела.'
    [[ $partition == "${disk}s1" && -c /dev/r$partition ]] || die 'Имя или тип устройства первого раздела не совпали с ожидаемыми.'
    read_disk_info "$partition" "$partition_info" || die 'Не удалось прочитать свойства раздела.'
    [[ $(plist_value "$partition_info" DeviceIdentifier) == "$partition" &&
       $(plist_value "$partition_info" DeviceNode) == "/dev/$partition" &&
       $(plist_value "$partition_info" WholeDisk) == false &&
       $(plist_value "$partition_info" ParentWholeDisk) == "$disk" &&
       -z $(plist_value "$partition_info" MountPoint || true) ]] || die 'Раздел смонтирован либо принадлежит другому диску.'
    mounts=$(/sbin/mount) || die 'Не удалось прочитать список смонтированных томов macOS.'
    if /usr/bin/awk -v device="/dev/$partition" '$1 == device { found=1 } END { exit !found }' <<< "$mounts"; then
        die 'Раздел снова смонтирован. Закройте использующие его приложения.'
    fi

    # Read the sector directly to verify the MBR signature, type and LBA limits.
    mbr_geometry=$("$SUDO" -n /bin/dd if="/dev/r$disk" bs="$sector_size" count=1 2>/dev/null |
        /usr/bin/od -An -v -tu1 | /usr/bin/awk '
            function u32(i) { return b[i] + 256*b[i+1] + 65536*b[i+2] + 16777216*b[i+3] }
            { for (i=1; i<=NF; i++) b[n++]=$i }
            END {
                if (n<512 || b[510]!=85 || b[511]!=170 || b[450]!=131) exit 1
                for (i=462; i<510; i++) if (b[i]!=0) exit 1
                start=u32(454); count=u32(458)
                if (!start || !count) exit 1
                printf "%.0f %.0f\n", start, count
            }
        ') || die 'С диска не прочиталась ожидаемая MBR с единственным разделом типа 0x83.'
    read -r mbr_start mbr_count <<< "$mbr_geometry"
    partition_size=$(plist_value "$partition_info" TotalSize) || die 'macOS не сообщила размер раздела.'
    partition_offset=$(plist_value "$partition_info" PartitionMapPartitionOffset || true)
    [[ $partition_size =~ ^[1-9][0-9]*$ ]] &&
        ((partition_size == mbr_count * sector_size &&
          (mbr_start + mbr_count) * sector_size <= disk_size &&
          disk_size - partition_size <= 16 * 1024 * 1024)) || die 'Границы раздела по MBR и diskutil не совпали.'
    if [[ -n $partition_offset && $partition_offset != "$((mbr_start * sector_size))" ]]; then
        die 'Смещение раздела по MBR и diskutil не совпало.'
    fi
}

mode=prepare
case ${1:-} in
    -h|--help) usage; exit 0 ;;
    --list) mode=list; shift ;;
    --preview) mode=preview; shift ;;
    --dependencies) mode=dependencies; shift ;;
esac
(($# <= 1)) || die 'Ожидался один аргумент вида /dev/diskN. См. --help.'
case "$mode" in
    list|dependencies) (($# == 0)) || die "Режим --$mode не принимает идентификатор диска." ;;
esac
[[ $(/usr/bin/uname -s) == Darwin ]] || die 'Этот скрипт предназначен для macOS.'
((EUID != 0)) || die 'Запустите скрипт обычным пользователем. Он сам вызовет sudo перед записью.'

work_dir=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/keenetic-usb.XXXXXXXX") || die 'Не удалось создать временный каталог.'
phase=''
lock_dir=''
cleanup() {
    local result=$?
    /bin/rm -rf -- "$work_dir"
    if [[ -n $lock_dir ]]; then
        /bin/rmdir "$lock_dir" 2>/dev/null || true
    fi
    if ((result != 0)) && [[ -n $phase ]]; then
        printf 'Последний этап — %s. Проверьте носитель перед повторным запуском.\n' "$phase" >&2
    fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

case "$mode" in
    list) list_usb_disks; exit 0 ;;
    dependencies)
        if ensure_format_dependencies; then exit 0; fi
        printf 'Проверка зависимостей завершена. Подготовка USB пока недоступна.\n'
        exit 1
        ;;
esac

selected=${1:-}
listed_signature=''
selected_title=''
if [[ -z $selected ]]; then
    [[ -t 0 ]] || die 'Укажите идентификатор диска аргументом.'
    list_usb_disks
    while :; do
        printf 'Номер USB-диска (0 — назад): '
        read -r choice || die 'Диск не выбран.'
        [[ $choice != 0 ]] || exit 0
        for ((entry = 1; entry <= listed_count; entry++)); do
            candidate=${listed_disks[$entry]}
            if [[ $choice == "$entry" || $choice == "$candidate" || $choice == "/dev/$candidate" ]]; then
                selected=$candidate
                listed_signature=${listed_signatures[$entry]}
                selected_title=${listed_titles[$entry]}
                break 2
            fi
        done
        printf 'Введите номер от 1 до %s.\n' "$listed_count" >&2
    done
    if [[ $mode == prepare ]]; then
        matches=0
        for title in "${listed_titles[@]}"; do
            if [[ $title == "$selected_title" ]]; then matches=$((matches + 1)); fi
        done
        ((matches == 1)) || die 'Несколько флешек выглядят одинаково. Оставьте подключённой только ту, которую хотите стереть, и повторите выбор.'
    fi
fi
disk=${selected#/dev/}
is_whole_disk_name "$disk" || die 'Укажите целый диск вида /dev/diskN, без номера раздела.'
assert_not_startup_disk
target_snapshot "$disk" "$work_dir/initial.plist" || die 'Нужен доступный для записи внешний физический диск USB с определяемым путём или серийным номером.'
[[ -z $listed_signature || $current_signature == "$listed_signature" ]] || die 'USB-диск изменился после показа списка. Запустите выбор заново.'
fingerprint=$current_signature
disk_size=$current_size
sector_size=$current_sector_size
[[ $disk_size =~ ^[1-9][0-9]{0,13}$ && $sector_size =~ ^(512|1024|2048|4096)$ ]] || die 'macOS не сообщила поддерживаемую геометрию USB-диска.'
((disk_size % sector_size == 0 && disk_size >= 16 * 1024 * 1024 && disk_size / sector_size <= 4294967296)) ||
    die 'Размер USB-диска выходит за границы этого профиля MBR и EXT4.'

if [[ -z $selected_title ]]; then
    "$DISKUTIL" list -plist "$disk" > "$work_dir/selected-layout.plist" || die 'Не удалось прочитать текущую разметку флешки.'
    selected_title=$(usb_title "$disk" "$work_dir/selected-layout.plist" "$current_name" "$disk_size")
fi
printf '\nВыбрана флешка %s.\n' "$selected_title"
printf 'Мастер полностью очистит её и создаст том «%s» в формате EXT4.\n' "$LABEL"
if [[ $mode == preview ]]; then
    "$DISKUTIL" list "$disk" || die 'Не удалось вывести текущую разметку.'
    exit 0
fi
[[ -t 0 && -t 1 ]] || die 'Запись доступна только из интерактивного терминала.'

if ! ensure_format_dependencies; then
    printf 'Подготовка отменена до записи на USB.\n'
    exit 0
fi
assert_same_target
printf '\nВсе разделы и файлы на флешке %s будут удалены.\n' "$selected_title"
while :; do
    printf 'Введите erase для очистки или 0 для отмены: '
    if ! IFS= read -r answer; then answer=0; fi
    case "$answer" in
        [Ee][Rr][Aa][Ss][Ee]) break ;;
        0|'') printf 'Очистка отменена. Данные на флешке сохранены.\n'; exit 0 ;;
        *) printf 'Введите erase или 0.\n' >&2 ;;
    esac
done
assert_same_target
lock_path="/private/tmp/keenetic-usb-prepare.$disk.lock"
/bin/mkdir "$lock_path" 2>/dev/null || die "Подготовка этого диска уже запущена или после прерванного запуска осталась папка $lock_path."
lock_dir=$lock_path
"$SUDO" -v || die 'Для записи нужны права администратора macOS.'

assert_same_target
"$DISKUTIL" unmountDisk "$disk" || die 'Не удалось размонтировать флешку. Закройте использующие её приложения.'
assert_same_target
phase='переразметка USB-диска'
"$SUDO" -n "$DISKUTIL" partitionDisk "$disk" 1 MBRFormat '%Linux%' '%noformat%' R || die 'diskutil не смог создать разметку MBR с типом Linux.'

"$SUDO" -v || die 'Не удалось подтвердить права администратора после разметки.'
assert_same_target
"$DISKUTIL" unmountDisk "$disk" || die 'Не удалось размонтировать новый раздел.'
assert_same_target
read_target_partition
expected_partition=$partition
expected_size=$partition_size
blocks=$((expected_size / FS_BLOCK_SIZE))
assert_same_target
phase='создание EXT4 на подтверждённом разделе'
"$SUDO" -n /usr/bin/env LC_ALL=C MKE2FS_CONFIG="$work_dir/mke2fs.conf" \
    "$mkfs" "${format_options[@]}" "/dev/r$partition" "$blocks" || die 'Не удалось создать EXT4.'

phase='проверка EXT4 и MBR'
"$SUDO" -v || die 'Не удалось подтвердить права администратора для проверки результата.'
assert_same_target
read_target_partition
[[ $partition == "$expected_partition" && $partition_size == "$expected_size" ]] || die 'Раздел изменился после форматирования.'
"$SUDO" -n /usr/bin/env LC_ALL=C "$fsck" -f -n "/dev/r$partition" || die 'e2fsck обнаружила ошибку при проверке нового раздела.'
"$SUDO" -n /usr/bin/env LC_ALL=C "$dumpfs" -h "/dev/r$partition" > "$work_dir/final.ext4" || die 'Не удалось прочитать суперблок EXT4.'
verify_ext4_header "$blocks" "$work_dir/final.ext4" || die 'Суперблок EXT4 не соответствует ожидаемому профилю.'

printf 'Проверено. /dev/%s, MBR 0x83, EXT4, метка %s, UUID %s.\n' "$partition" "$LABEL" "$fs_uuid"
phase='безопасное извлечение уже проверенной флешки'
assert_same_target
"$DISKUTIL" eject "$disk" || die 'Формат проверен. Выполните безопасное извлечение через Finder или Дисковую утилиту.'
phase=''
printf 'Флешку можно извлечь.\n'

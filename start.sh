#!/bin/bash
# Public macOS entry point. The package URL and hashes refer to a fixed release.
start_keenetic_usb() (
    set -euo pipefail
    umask 077

    case "${1:-}" in
        --help|-h)
            printf 'Usage: start.sh [--check | --list | --preview [diskN]]\n'
            exit 0
            ;;
        ''|--check|--list)
            if (($# > 1)); then printf 'Too many arguments.\n' >&2; exit 2; fi
            ;;
        --preview)
            if (($# > 2)); then printf 'Too many arguments.\n' >&2; exit 2; fi
            ;;
        *) printf 'Unknown option. Use --help.\n' >&2; exit 2 ;;
    esac

    if [[ $(/usr/bin/uname -s) != Darwin ]]; then
        printf 'This launcher is for macOS.\n' >&2
        exit 1
    fi

    case "$(/usr/bin/uname -m)" in
        arm64) arch=arm64; sha=c9fae73277f2bb4e8357f06e779dcbccb8d84d643dbe47f7e24bd795c25de78d ;;
        x86_64) arch=amd64; sha=1145e686639ee78b2d3a6a3fde6da835b5864e928b88898379655591c253e6ad ;;
        *) printf 'Unsupported Mac processor.\n' >&2; exit 1 ;;
    esac

    if (($# == 0)) && ! ( : </dev/tty ) 2>/dev/null; then
        printf 'Run this command in an interactive macOS Terminal window.\n' >&2
        exit 1
    fi

    work=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/keenusb.XXXXXXXX")
    trap '/bin/rm -rf -- "$work"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    base=https://raw.githubusercontent.com/tributilfosfat/keenetic-usb-prep/e1a38abd61f25410e5c9054f6592d3d6882d76a9/packages/v0.1.0-alpha.1
    package=keenetic-usb-prep-macos-$arch.zip
    /usr/bin/curl -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 10 --max-time 120 \
        "$base/$package" -o "$work/$package"
    (cd "$work" && printf '%s  %s\n' "$sha" "$package" | /usr/bin/shasum -a 256 -c -)
    if [[ ${1:-} == --check ]]; then
        /usr/bin/unzip -tq "$work/$package"
        exit 0
    fi
    /usr/bin/unzip -q "$work/$package" -d "$work"

    if (($#)); then
        /bin/bash "$work/keenetic-macos.sh" --prepare "$@"
    else
        /bin/bash "$work/keenetic-macos.sh" </dev/tty
    fi
)

start_keenetic_usb "$@"

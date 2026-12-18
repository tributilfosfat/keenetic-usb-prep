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
        arm64) arch=arm64; sha=40d228a19c563d569cef0948b1062baadf6ca1fed63691c6f3f82881805686ec ;;
        x86_64) arch=amd64; sha=0328e04c5382eb1f5b2e462e3250211ffad343f5c16b033a4a986310f7a1a9d3 ;;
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

    version=v0.1.0-alpha.2
    base=https://raw.githubusercontent.com/tributilfosfat/keenetic-usb-prep/12dbe7fbef5ca1cb673c1e2b725da5ab37efa55f/packages/$version
    package=keenetic-usb-prep-macos-$arch.zip
    /usr/bin/curl -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 10 --max-time 120 \
        "$base/$package" -o "$work/$package"
    (cd "$work" && printf '%s  %s\n' "$sha" "$package" | /usr/bin/shasum -a 256 -c -)
    printf 'Keenetic USB Prep %s\n' "$version"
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

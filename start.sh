#!/bin/bash
# Public macOS entry point. The package URL and hashes refer to a fixed release.
start_keenetic_usb() (
    set -euo pipefail
    umask 077

    case "${1:-}" in
        --help|-h)
            printf 'Usage: start.sh [--check | --dependencies | --list | --preview [diskN]]\n'
            exit 0
            ;;
        ''|--check|--dependencies|--list)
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
        arm64) arch=arm64; sha=8fa533a3658031b2073a96f955529b5bb120e9a720d69a7e0f83550c17ca3334 ;;
        x86_64) arch=amd64; sha=466b664751489f110ab7279f5f7107786cc61321ee6d5c179681b6ca8c987037 ;;
        *) printf 'Unsupported Mac processor.\n' >&2; exit 1 ;;
    esac

    interactive=0
    case "${1:-}" in
        ''|--dependencies) interactive=1 ;;
        --preview) if (($# == 1)); then interactive=1; fi ;;
    esac
    if ((interactive)) && ! ( : </dev/tty ) 2>/dev/null; then
        printf 'Run this command in an interactive macOS Terminal window.\n' >&2
        exit 1
    fi

    work=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/keenusb.XXXXXXXX")
    trap '/bin/rm -rf -- "$work"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    version=v0.1.0-alpha.3
    base=https://raw.githubusercontent.com/tributilfosfat/keenetic-usb-prep/3e5958be1d66a933f84af17a4ba5d83c29366597/packages/$version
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

    args=("$work/keenetic-macos.sh")
    if (($#)); then args+=(--prepare "$@"); fi
    if ((interactive)); then
        /bin/bash "${args[@]}" </dev/tty
    else
        /bin/bash "${args[@]}"
    fi
)

start_keenetic_usb "$@"

#!/bin/bash
set -euo pipefail
umask 022

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
output=${1:-$root/dist}
mkdir -p "$output"
output=$(CDPATH= cd -- "$output" && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

for pair in darwin/arm64 darwin/amd64 windows/amd64 windows/arm64; do
    os=${pair%/*}; arch=${pair#*/}
    bundle="$work/$os-$arch"
    mkdir -p "$bundle/bin"
    case "$os" in
        darwin)
            name=macos; extension=''
            cp "$root/keenetic-macos.sh" "$root/prepare-macos.sh" "$bundle/"
            chmod 755 "$bundle/keenetic-macos.sh" "$bundle/prepare-macos.sh"
            ;;
        windows)
            name=windows; extension='.exe'
            cp "$root/keenetic-windows.ps1" "$root/prepare-windows.ps1" "$bundle/"
            cp -R "$root/assets" "$bundle/"
            ;;
    esac
    cp "$root/README.md" "$root/routes-default.json" "$root/router-stage.sh" "$bundle/"
    for tool in profilecheck routeedit; do
        (cd "$root/tools/$tool" && env GOOS="$os" GOARCH="$arch" CGO_ENABLED=0 \
            go build -trimpath -buildvcs=false -ldflags='-s -w' -o "$bundle/bin/$tool$extension" .)
    done
    archive="keenetic-usb-prep-$name-$arch.zip"
    (cd "$bundle" && /usr/bin/zip -qr "$work/$archive" .)
    mv "$work/$archive" "$output/$archive"
done
(cd "$output" && shasum -a 256 keenetic-usb-prep-*.zip > SHA256SUMS.txt)

# Запуск одной командой

Команды ниже открывают меню выпуска `v0.1.0-alpha.1`. Они определяют архитектуру, скачивают нужный архив с GitHub и сверяют его с зафиксированной контрольной суммой перед распаковкой и запуском. Меню открывается после загрузки. Стирание диска требует отдельного выбора и подтверждения.

## macOS

Вставь строку в Terminal под своим обычным пользователем.

```bash
(set -e; case "$(uname -m)" in arm64) a=arm64; h=c9fae73277f2bb4e8357f06e779dcbccb8d84d643dbe47f7e24bd795c25de78d;; x86_64) a=amd64; h=1145e686639ee78b2d3a6a3fde6da835b5864e928b88898379655591c253e6ad;; *) echo 'Unsupported CPU'; exit 1;; esac; d=$(mktemp -d); trap 'rm -rf -- "$d"' EXIT; n="keenetic-usb-prep-macos-$a.zip"; curl -fsSL "https://raw.githubusercontent.com/tributilfosfat/keenetic-usb-prep/e1a38abd61f25410e5c9054f6592d3d6882d76a9/packages/v0.1.0-alpha.1/$n" -o "$d/$n"; printf '%s  %s\n' "$h" "$d/$n" | shasum -a 256 -c -; unzip -q "$d/$n" -d "$d"; bash "$d/keenetic-macos.sh")
```

## Windows

Для подготовки флешки открой PowerShell от имени администратора. Для проверки ключа или редактирования маршрутов достаточно обычного окна.

```powershell
& { $ErrorActionPreference='Stop'; $a=$env:PROCESSOR_ARCHITEW6432; if(!$a){$a=$env:PROCESSOR_ARCHITECTURE}; $h=@{AMD64='12af40de6819bcec0c054c7cb8861a79d71f55615d9165196f181312858657b4';ARM64='2c55baefac9257ad78c3bc1b8078fef16ec0b555ca333bf9d071e4edb7ca5335'}[$a]; if(!$h){throw 'Unsupported CPU'}; $d=Join-Path ([IO.Path]::GetTempPath()) ('keenusb-'+[guid]::NewGuid()); New-Item -ItemType Directory -Path $d | Out-Null; try { $n='keenetic-usb-prep-windows-'+$a.ToLowerInvariant()+'.zip'; $f=Join-Path $d $n; Invoke-WebRequest -UseBasicParsing -Uri "https://raw.githubusercontent.com/tributilfosfat/keenetic-usb-prep/e1a38abd61f25410e5c9054f6592d3d6882d76a9/packages/v0.1.0-alpha.1/$n" -OutFile $f; if((Get-FileHash -LiteralPath $f -Algorithm SHA256).Hash -ne $h){throw 'SHA-256 mismatch'}; Unblock-File -LiteralPath $f; Expand-Archive -LiteralPath $f -DestinationPath $d; & (Join-Path $d 'keenetic-windows.ps1') } finally { Remove-Item -LiteralPath $d -Recurse -Force } }
```

Архивы также доступны на странице [выпуска](https://github.com/tributilfosfat/keenetic-usb-prep/tree/e1a38abd61f25410e5c9054f6592d3d6882d76a9/packages/v0.1.0-alpha.1). Подробности и границы текущей версии описаны в [README](README.md).

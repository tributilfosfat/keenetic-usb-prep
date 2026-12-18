# Запуск одной командой

Команды определяют архитектуру, скачивают нужный архив с GitHub и сверяют его с зафиксированной контрольной суммой перед распаковкой и запуском. Стирание диска требует отдельного выбора и подтверждения.

## macOS

Вставь строку в Terminal под своим обычным пользователем. В выпуске `v0.1.0-alpha.2` флешка выбирается по номеру в списке.

```bash
curl -fsSL https://raw.githubusercontent.com/tributilfosfat/keenetic-usb-prep/main/start.sh | bash
```

Публичный [start.sh](start.sh) выбирает архив под Apple Silicon или Intel и проверяет его SHA‑256. Для проверки только скачивания и целостности замени `| bash` на `| bash -s -- --check`. Параметр `--list` показывает доступные USB для подготовки, а `--preview /dev/diskN` показывает план для указанного диска без записи.

## Windows

Для подготовки флешки открой PowerShell от имени администратора. Для проверки ключа или редактирования маршрутов достаточно обычного окна.

```powershell
& { $ErrorActionPreference='Stop'; $a=$env:PROCESSOR_ARCHITEW6432; if(!$a){$a=$env:PROCESSOR_ARCHITECTURE}; $h=@{AMD64='12af40de6819bcec0c054c7cb8861a79d71f55615d9165196f181312858657b4';ARM64='2c55baefac9257ad78c3bc1b8078fef16ec0b555ca333bf9d071e4edb7ca5335'}[$a]; if(!$h){throw 'Unsupported CPU'}; $d=Join-Path ([IO.Path]::GetTempPath()) ('keenusb-'+[guid]::NewGuid()); New-Item -ItemType Directory -Path $d | Out-Null; try { $n='keenetic-usb-prep-windows-'+$a.ToLowerInvariant()+'.zip'; $f=Join-Path $d $n; Invoke-WebRequest -UseBasicParsing -Uri "https://raw.githubusercontent.com/tributilfosfat/keenetic-usb-prep/e1a38abd61f25410e5c9054f6592d3d6882d76a9/packages/v0.1.0-alpha.1/$n" -OutFile $f; if((Get-FileHash -LiteralPath $f -Algorithm SHA256).Hash -ne $h){throw 'SHA-256 mismatch'}; Unblock-File -LiteralPath $f; Expand-Archive -LiteralPath $f -DestinationPath $d; & (Join-Path $d 'keenetic-windows.ps1') } finally { Remove-Item -LiteralPath $d -Recurse -Force } }
```

Ручная загрузка доступна в каталогах [macOS](https://github.com/tributilfosfat/keenetic-usb-prep/tree/12dbe7fbef5ca1cb673c1e2b725da5ab37efa55f/packages/v0.1.0-alpha.2) и [Windows](https://github.com/tributilfosfat/keenetic-usb-prep/tree/e1a38abd61f25410e5c9054f6592d3d6882d76a9/packages/v0.1.0-alpha.1). Подробности и границы текущей версии описаны в [README](README.md).

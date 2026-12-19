# Запуск одной командой

Команды определяют архитектуру, скачивают нужный архив с GitHub и сверяют его с зафиксированной контрольной суммой перед распаковкой и запуском. Стирание диска требует отдельного выбора и подтверждения.

## macOS

Вставь строку в Terminal под своим обычным пользователем. В выпуске `v0.1.0-alpha.6` пункт `1` проверяет и предлагает установить зависимости USB. Пункт `2` готовит флешку. Выбери её по имени и размеру, затем введи `erase` для очистки или `0` для отмены.

```bash
curl -fsSL https://raw.githubusercontent.com/tributilfosfat/keenetic-usb-prep/main/start.sh | bash
```

Публичный [start.sh](start.sh) выбирает архив под Apple Silicon или Intel и проверяет его SHA‑256. Для проверки только скачивания и целостности замени `| bash` на `| bash -s -- --check`. Для проверки зависимостей без меню используй `| bash -s -- --dependencies`. Параметр `--list` показывает доступные USB, а `--preview /dev/diskN` показывает план для указанного диска без записи.

Пункт `3` автоматически проверяет ключ или подписку сразу после вставки. Пункт `9` изменяет существующее правило. Чтобы сохранить JSON на компьютере без флешки и SSH, выбери `8 → 1`. Для `4` и `8 → 2` сначала подключи флешку с Entware к роутеру.

## Windows

Для подготовки флешки открой PowerShell от имени администратора. Для проверки ключа или редактирования маршрутов достаточно обычного окна.

```powershell
& { $ErrorActionPreference='Stop'; $a=$env:PROCESSOR_ARCHITEW6432; if(!$a){$a=$env:PROCESSOR_ARCHITECTURE}; $h=@{AMD64='13e4619ab4631cb0ec470b198a5979941c970ab73ebcc4f3f14464e46dfe5716';ARM64='e2ba71bea23f8161f8043abf9b9924b2489f21c30a660b9be20e3818bd996296'}[$a]; if(!$h){throw 'Unsupported CPU'}; $d=Join-Path ([IO.Path]::GetTempPath()) ('keenusb-'+[guid]::NewGuid()); New-Item -ItemType Directory -Path $d | Out-Null; try { $n='keenetic-usb-prep-windows-'+$a.ToLowerInvariant()+'.zip'; $f=Join-Path $d $n; Invoke-WebRequest -UseBasicParsing -Uri "https://raw.githubusercontent.com/tributilfosfat/keenetic-usb-prep/81a55c60df10f5cac23d39b528c81bcd3a1e80fe/packages/v0.1.0-alpha.6/$n" -OutFile $f; if((Get-FileHash -LiteralPath $f -Algorithm SHA256).Hash -ne $h){throw 'SHA-256 mismatch'}; Unblock-File -LiteralPath $f; Expand-Archive -LiteralPath $f -DestinationPath $d; & (Join-Path $d 'keenetic-windows.ps1') } finally { Remove-Item -LiteralPath $d -Recurse -Force } }
```

Ручная загрузка для macOS и Windows доступна в [каталоге версии](https://github.com/tributilfosfat/keenetic-usb-prep/tree/81a55c60df10f5cac23d39b528c81bcd3a1e80fe/packages/v0.1.0-alpha.6). Подробности и границы текущей версии описаны в [README](README.md).

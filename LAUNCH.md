# Запуск одной командой

Команды определяют архитектуру, скачивают нужный архив с GitHub и сверяют его с зафиксированной контрольной суммой перед распаковкой и запуском. Стирание диска требует отдельного выбора и подтверждения.

## macOS

Вставь строку в Terminal под своим обычным пользователем. В выпуске `v0.1.0-alpha.5` пункт `1` проверяет и предлагает установить зависимости USB. Пункт `2` готовит флешку. Выбери её по имени и размеру, затем введи `erase` для очистки или `0` для отмены.

```bash
curl -fsSL https://raw.githubusercontent.com/tributilfosfat/keenetic-usb-prep/main/start.sh | bash
```

Публичный [start.sh](start.sh) выбирает архив под Apple Silicon или Intel и проверяет его SHA‑256. Для проверки только скачивания и целостности замени `| bash` на `| bash -s -- --check`. Для проверки зависимостей без меню используй `| bash -s -- --dependencies`. Параметр `--list` показывает доступные USB, а `--preview /dev/diskN` показывает план для указанного диска без записи.

## Windows

Для подготовки флешки открой PowerShell от имени администратора. Для проверки ключа или редактирования маршрутов достаточно обычного окна.

```powershell
& { $ErrorActionPreference='Stop'; $a=$env:PROCESSOR_ARCHITEW6432; if(!$a){$a=$env:PROCESSOR_ARCHITECTURE}; $h=@{AMD64='2104a51ea14e31c2b38575859b5dcfd39bebf30023557384d470ee0af5ae8337';ARM64='8f3bc9df4d05aa9d28e47ac1c36b069c35f24630e1947b1256018dfec66ffb9c'}[$a]; if(!$h){throw 'Unsupported CPU'}; $d=Join-Path ([IO.Path]::GetTempPath()) ('keenusb-'+[guid]::NewGuid()); New-Item -ItemType Directory -Path $d | Out-Null; try { $n='keenetic-usb-prep-windows-'+$a.ToLowerInvariant()+'.zip'; $f=Join-Path $d $n; Invoke-WebRequest -UseBasicParsing -Uri "https://raw.githubusercontent.com/tributilfosfat/keenetic-usb-prep/3f61f52523ecf1707c228df6c802a55f0f009f9d/packages/v0.1.0-alpha.5/$n" -OutFile $f; if((Get-FileHash -LiteralPath $f -Algorithm SHA256).Hash -ne $h){throw 'SHA-256 mismatch'}; Unblock-File -LiteralPath $f; Expand-Archive -LiteralPath $f -DestinationPath $d; & (Join-Path $d 'keenetic-windows.ps1') } finally { Remove-Item -LiteralPath $d -Recurse -Force } }
```

Ручная загрузка для macOS и Windows доступна в [каталоге версии](https://github.com/tributilfosfat/keenetic-usb-prep/tree/3f61f52523ecf1707c228df6c802a55f0f009f9d/packages/v0.1.0-alpha.5). Подробности и границы текущей версии описаны в [README](README.md).

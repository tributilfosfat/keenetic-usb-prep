#requires -Version 5.1
[CmdletBinding()]
param([switch] $Prepare, [switch] $Plan)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot

if ($Plan) {
    & (Join-Path $root 'prepare-windows.ps1') -Plan
    return
}
if ($Prepare) {
    & (Join-Path $root 'prepare-windows.ps1')
    return
}
if ($env:OS -ne 'Windows_NT') { throw 'Это меню предназначено для Windows.' }
$profileCheck = Join-Path $root 'bin/profilecheck.exe'
$routeEdit = Join-Path $root 'bin/routeedit.exe'
$baseline = Join-Path $root 'routes-default.json'
$stateDirectory = Join-Path $env:LOCALAPPDATA 'keenetic-usb-prep'
$state = Join-Path $stateDirectory 'routes.json'
$savedProfile = $null
$lastAddress = '192.168.1.1'
$lastPort = '22'
$lastLogin = 'admin'
if (!(Test-Path -LiteralPath $profileCheck -PathType Leaf) -or !(Test-Path -LiteralPath $routeEdit -PathType Leaf)) {
    throw 'Распакуй пакет выпуска целиком. В нём должна быть папка bin. Для одной только подготовки USB доступен параметр -Prepare.'
}

function Invoke-Route {
    & $routeEdit --state $state --base $baseline @args
}

function Start-ConsoleProcess {
    param([string] $File, [string] $ArgumentLine, [string] $Profile, [switch] $ReadStageOutput)

    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = $File
    $start.Arguments = $ArgumentLine
    $start.UseShellExecute = $false
    $start.RedirectStandardInput = $PSBoundParameters.ContainsKey('Profile')
    $start.RedirectStandardOutput = $ReadStageOutput.IsPresent
    if ($ReadStageOutput) { $start.StandardOutputEncoding = [Text.Encoding]::UTF8 }
    $process = [Diagnostics.Process]::Start($start)
    try {
        if ($start.RedirectStandardInput) {
            try {
                $bytes = [Text.Encoding]::UTF8.GetBytes($Profile + "`n")
                $inputPipe = $process.StandardInput.BaseStream
                $inputPipe.Write($bytes, 0, $bytes.Length)
            } catch [IO.IOException] {
                # The child may already have printed its startup error.
            } finally {
                $process.StandardInput.BaseStream.Close()
            }
        }
        $saved = $false
        $missingShell = $false
        if ($ReadStageOutput) {
            # Keep stderr attached to the console so OpenSSH can prompt normally.
            while ($null -ne ($line = $process.StandardOutput.ReadLine())) {
                if ($line -ceq 'KEENUSB_DRAFT_SAVED') { $saved = $true; continue }
                if ($line -match '/opt/bin/sh.*(executable not found|No such file)') { $missingShell = $true }
                Write-Host $line
            }
        }
        $process.WaitForExit()
        if ($ReadStageOutput) {
            return [pscustomobject]@{ Saved = $saved; MissingShell = $missingShell }
        }
        return $process.ExitCode
    } finally {
        $process.Dispose()
    }
}

function Read-ProfileLink {
    if ($script:savedProfile) {
        switch (Read-Host '1 — использовать прежнюю ссылку, 2 — вставить другую, 0 — назад') {
            '1' { return $script:savedProfile }
            '2' { }
            default { return }
        }
    }
    return ([string](Read-Host 'Вставь ссылку VLESS или HTTPS-подписку (пустой Enter — назад)')).Trim()
}

function Invoke-ProfileCheck {
    $profile = Read-ProfileLink
    if (!$profile) { return }
    Write-Host 'Проверяю формат, затем автоматически проверю соединение с этого компьютера. Ctrl+C — прервать проверку.'
    $status = Start-ConsoleProcess -File $profileCheck -ArgumentLine '' -Profile $profile
    if ($status -eq 0 -or $status -eq 1) { $script:savedProfile = $profile }
}

function Show-Xray {
    $xray = Get-Command xray.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($xray) {
        Write-Host "Xray из PATH: $($xray.Source)"
        Write-Host 'Для удаления установленной копии используй тот же способ, которым её установили.'
    } else {
        Write-Host 'Xray в PATH не найден.'
    }
    Write-Host 'Если для проверки нужна копия мастера, он скачивает её во временную папку и удаляет после проверки.'
}

function Get-RoutingDraft {
    $export = (Invoke-Route export) -join "`n"
    if ($LASTEXITCODE -ne 0 -or !$export) { throw 'Не удалось подготовить черновик маршрутов.' }
    return $export
}

function Save-LocalRoutingDraft {
    $export = Get-RoutingDraft
    $null = [IO.Directory]::CreateDirectory($stateDirectory)
    $name = 'routing-draft-' + [Guid]::NewGuid().ToString('N') + '.json'
    $destination = Join-Path $stateDirectory $name
    $temporary = "$destination.tmp"
    $file = [IO.File]::Open($temporary, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write)
    try {
        try {
            $bytes = [Text.Encoding]::UTF8.GetBytes($export + "`n")
            $file.Write($bytes, 0, $bytes.Length)
        } finally {
            $file.Dispose()
        }
        [IO.File]::Move($temporary, $destination)
    } finally {
        [IO.File]::Delete($temporary)
    }
    Write-Host "Черновик Xray сохранён на компьютере:`n$destination"
}

function Save-RoutingDraft {
    Write-Host "1  Сохранить JSON на компьютере`n2  Отправить черновик на флешку роутера по SSH`n0  Назад"
    switch (Read-Host 'Выбор') {
        '1' { Save-LocalRoutingDraft }
        '2' { Send-RouterDraft routes }
    }
}

function Quote-WindowsArgument {
    param([string] $Value)
    return '"' + (($Value -replace '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1') + '"'
}

function Send-RouterDraft {
    param([ValidateSet('profile', 'routes')] [string] $Operation)
    $ssh = Get-Command ssh.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (!$ssh) { throw 'Для входа нужен клиент OpenSSH. Его можно включить в разделе «Дополнительные компоненты» Windows.' }
    Write-Host 'Этот шаг записывает черновик на USB. Сначала вставь EXT4-флешку с Entware и выбери её в «Менеджере пакетов OPKG».'
    Write-Host 'Пустой Enter принимает значение в скобках.'
    $router = Read-Host "Адрес роутера [$script:lastAddress]"
    if (!$router) { $router = $script:lastAddress }
    if ($router -notmatch '^[A-Za-z0-9][A-Za-z0-9.-]*$') { throw 'Введи адрес или имя роутера.' }
    while ($true) {
        $port = Read-Host "Порт SSH [$script:lastPort], 0 — назад"
        if (!$port) { $port = $script:lastPort }
        if ($port -eq '0') { return }
        if ($port -notmatch '^[0-9]{1,5}$' -or [int]$port -lt 1 -or [int]$port -gt 65535) {
            Write-Host 'Введи номер порта от 1 до 65535.'
            continue
        }
        $client = [Net.Sockets.TcpClient]::new()
        try {
            if ($client.ConnectAsync($router, [int]$port).Wait(3000)) { break }
        } catch { } finally { $client.Dispose() }
        Write-Host "На ${router}:$port соединение не открылось, поэтому пароля ещё не будет. Сверь порт SSH в настройках роутера или введи 0."
    }
    $login = Read-Host "Логин SSH [$script:lastLogin]"
    if (!$login) { $login = $script:lastLogin }
    if ($login -notmatch '^[A-Za-z0-9_][A-Za-z0-9_.-]*$') { throw 'Проверь имя пользователя SSH.' }
    $script:lastAddress = $router
    $script:lastPort = $port
    $script:lastLogin = $login
    $profile = $null
    $tty = '-tt'
    $payload = [Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $root 'router-stage.sh')))
    $routing = ''
    if ($Operation -eq 'routes') {
        $export = Get-RoutingDraft
        $routing = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($export))
    } else {
        $profile = Read-ProfileLink
        if (!$profile) { return }
        $Operation = 'profile-stdin'
        $tty = '-T'
    }
    $remoteCommand = 'exec /opt/bin/sh -c "exec 3<&0; printf ''%s'' ''{0}'' | base64 -d | /opt/bin/sh -s -- ''{1}'' ''{2}''"' -f $payload, $Operation, $routing
    $arguments = @(
        $tty, '-F', 'none', '-p', $port,
        '-o', 'StrictHostKeyChecking=ask', '-o', 'UpdateHostKeys=no',
        '-o', 'PubkeyAuthentication=no', '-o', 'PreferredAuthentications=keyboard-interactive,password',
        '-o', 'NumberOfPasswordPrompts=1', '-o', 'ConnectTimeout=8', "$login@$router", $remoteCommand
    )
    $argumentLine = ($arguments | ForEach-Object { Quote-WindowsArgument $_ }) -join ' '
    if ($argumentLine.Length -gt 30000) { throw 'Черновик слишком большой для отправки этой командой Windows. Сохрани его как JSON на компьютере через пункт 8.' }
    Write-Host "Подключаюсь к ${router}:$port. Если SSH попросит пароль, ввод будет скрыт."
    $options = @{ File = $ssh.Source; ArgumentLine = $argumentLine; ReadStageOutput = $true }
    if ($profile) { $options.Profile = $profile }
    $status = Start-ConsoleProcess @options
    if ($status.Saved) { return }
    if ($status.MissingShell) {
        Write-Warning 'Пароль принят. Черновик не записан: роутер не нашёл /opt/bin/sh. Проверь EXT4-флешку с Entware в «Менеджере пакетов OPKG».'
    } else {
        Write-Warning 'Сохранение не подтверждено. Прочитай сообщение SSH выше. Для отправки нужна EXT4-флешка с работающим Entware.'
    }
}

while ($true) {
    Write-Host @'

1  Проверить зависимости USB и показать флешки
2  Подготовить флешку
3  Проверить ключ VLESS или подписку
4  Отправить ключ или подписку на USB роутера
5  Показать маршруты
6  Добавить маршрут
7  Удалить маршрут
8  Сохранить черновик маршрутов (компьютер или USB роутера)
9  Изменить существующий маршрут
10  Проверить наличие Xray на компьютере
0  Выйти
'@
    try {
        switch (Read-Host 'Выбор') {
            '1' { & (Join-Path $root 'prepare-windows.ps1') -Plan }
            '2' { & (Join-Path $root 'prepare-windows.ps1') }
            '3' { Invoke-ProfileCheck }
            '4' { Send-RouterDraft profile }
            '5' { Invoke-Route show }
            '6' { Invoke-Route add-menu }
            '7' { Invoke-Route remove-menu }
            '8' { Save-RoutingDraft }
            '9' { Invoke-Route edit-menu }
            '10' { Show-Xray }
            '0' { return }
            default { Write-Host 'Выбери пункт из меню.' }
        }
    } catch { Write-Warning $_.Exception.Message }
}

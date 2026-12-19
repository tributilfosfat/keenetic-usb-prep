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
if ($env:OS -ne 'Windows_NT') { throw 'This menu is for Windows.' }
$profileCheck = Join-Path $root 'bin/profilecheck.exe'
$routeEdit = Join-Path $root 'bin/routeedit.exe'
$baseline = Join-Path $root 'routes-default.json'
$state = Join-Path $env:LOCALAPPDATA 'keenetic-usb-prep/routes.json'
$savedProfile = $null
$lastAddress = '192.168.1.1'
$lastPort = '22'
$lastLogin = 'admin'
if (!(Test-Path -LiteralPath $profileCheck -PathType Leaf) -or !(Test-Path -LiteralPath $routeEdit -PathType Leaf)) {
    throw 'Use the release package containing the bin directory. For USB preparation only, use -Prepare.'
}

function Invoke-Route {
    & $routeEdit --state $state --base $baseline @args
}

function Start-ConsoleProcess {
    param([string] $File, [string] $ArgumentLine, [Security.SecureString] $Profile)

    $start = New-Object System.Diagnostics.ProcessStartInfo
    $start.FileName = $File
    $start.Arguments = $ArgumentLine
    $start.UseShellExecute = $false
    $start.RedirectStandardInput = $null -ne $Profile
    $process = [Diagnostics.Process]::Start($start)
    try {
        if ($null -ne $Profile) {
            $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Profile)
            try {
                $process.StandardInput.Write([Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr))
                $process.StandardInput.Write("`n")
            } catch [IO.IOException] {
                # The checker may have already exited with its dependency error.
            } finally {
                [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
                $process.StandardInput.Close()
            }
        }
        $process.WaitForExit()
        return $process.ExitCode
    } finally {
        $process.Dispose()
    }
}

function Invoke-ProfileCheck {
    $profile = $null
    if ($null -ne $script:savedProfile) {
        switch (Read-Host '1 - use the previous link, 2 - paste another, 0 - back') {
            '1' { $profile = $script:savedProfile.Copy() }
            '2' { }
            default { return }
        }
    }
    if ($null -eq $profile) {
        $profile = Read-Host 'Paste a VLESS link or HTTPS subscription (hidden, Enter to cancel)' -AsSecureString
    }
    try {
        if ($profile.Length -eq 0) { return }
        if ((Start-ConsoleProcess -File $profileCheck -ArgumentLine '--syntax-only' -Profile $profile) -ne 0) { return }
        if ($null -ne $script:savedProfile) { $script:savedProfile.Dispose() }
        $script:savedProfile = $profile.Copy()
        Write-Host 'The link is saved in this session only. The connection test downloads a temporary Xray if needed.'
        if ((Read-Host '1 - test the connection, 0 - back') -eq '1') {
            $null = Start-ConsoleProcess -File $profileCheck -ArgumentLine '' -Profile $profile
        }
    } finally {
        $profile.Dispose()
    }
}

function Quote-WindowsArgument {
    param([string] $Value)
    return '"' + (($Value -replace '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1') + '"'
}

function Send-RouterDraft {
    param([ValidateSet('profile', 'routes')] [string] $Operation)
    $ssh = Get-Command ssh.exe -CommandType Application -ErrorAction SilentlyContinue
    if (!$ssh) { throw 'Windows OpenSSH Client is required for router login. Enable it in Optional Features.' }
    $router = Read-Host "Router address [$script:lastAddress]"
    if (!$router) { $router = $script:lastAddress }
    if ($router -notmatch '^[A-Za-z0-9][A-Za-z0-9.-]*$') { throw 'Enter the address or hostname of the router.' }
    while ($true) {
        $port = Read-Host "SSH port [$script:lastPort], 0 - back"
        if (!$port) { $port = $script:lastPort }
        if ($port -eq '0') { return }
        if ($port -notmatch '^[0-9]{1,5}$' -or [int]$port -lt 1 -or [int]$port -gt 65535) {
            Write-Host 'Enter a port from 1 to 65535.'
            continue
        }
        $client = [Net.Sockets.TcpClient]::new()
        try {
            if ($client.ConnectAsync($router, [int]$port).Wait(3000)) { break }
        } catch { } finally { $client.Dispose() }
        Write-Host "Could not open ${router}:$port, so SSH has not reached the password prompt. Check the SSH port or enter 0."
    }
    $login = Read-Host "Router SSH login [$script:lastLogin]"
    if (!$login) { $login = $script:lastLogin }
    if ($login -notmatch '^[A-Za-z0-9_][A-Za-z0-9_.-]*$') { throw 'Check the SSH login.' }
    $script:lastAddress = $router
    $script:lastPort = $port
    $script:lastLogin = $login
    $profile = $null
    $tty = '-tt'
    if ($Operation -eq 'profile' -and $null -ne $script:savedProfile) {
        switch (Read-Host '1 - send the previous link, 2 - paste another after login, 0 - back') {
            '1' { $Operation = 'profile-stdin'; $tty = '-T'; $profile = $script:savedProfile }
            '2' { }
            default { return }
        }
    }
    $payload = [Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $root 'router-stage.sh')))
    $routing = ''
    if ($Operation -eq 'routes') {
        $export = (Invoke-Route export) -join "`n"
        if ($LASTEXITCODE -ne 0 -or !$export) { throw 'Route export failed.' }
        $routing = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($export))
    }
    $remoteCommand = 'exec /opt/bin/sh -c "exec 3<&0; printf ''%s'' ''{0}'' | base64 -d | /opt/bin/sh -s -- ''{1}'' ''{2}''"' -f $payload, $Operation, $routing
    $arguments = @(
        $tty, '-F', 'none', '-p', $port,
        '-o', 'StrictHostKeyChecking=ask', '-o', 'UpdateHostKeys=no',
        '-o', 'PubkeyAuthentication=no', '-o', 'PreferredAuthentications=keyboard-interactive,password',
        '-o', 'NumberOfPasswordPrompts=1', '-o', 'ConnectTimeout=8', "$login@$router", $remoteCommand
    )
    $argumentLine = ($arguments | ForEach-Object { Quote-WindowsArgument $_ }) -join ' '
    Write-Host "Connecting to ${router}:$port. If SSH asks for your password, typing it will be hidden."
    if ((Start-ConsoleProcess -File $ssh.Source -ArgumentLine $argumentLine -Profile $profile) -ne 0) {
        Write-Warning 'The draft was not confirmed. Check the SSH message and whether Entware is installed on the USB drive.'
    }
}

try { while ($true) {
    Write-Host @'

1  Check USB requirements and list drives
2  Prepare USB
3  Check a VLESS link or subscription
4  Stage a key or subscription over SSH
5  Show routing rules
6  Add an editable rule
7  Delete an editable rule
8  Save a draft of routing rules over SSH
0  Exit
'@
    try {
        switch (Read-Host 'Select') {
            '1' { & (Join-Path $root 'prepare-windows.ps1') -Plan }
            '2' { & (Join-Path $root 'prepare-windows.ps1') }
            '3' { Invoke-ProfileCheck }
            '4' { Send-RouterDraft profile }
            '5' { Invoke-Route show }
            '6' { Invoke-Route add-menu }
            '7' { Invoke-Route remove-menu }
            '8' { Send-RouterDraft routes }
            '0' { return }
            default { Write-Host 'Choose an item from the menu.' }
        }
    } catch { Write-Warning $_.Exception.Message }
} } finally {
    if ($null -ne $savedProfile) { $savedProfile.Dispose() }
}

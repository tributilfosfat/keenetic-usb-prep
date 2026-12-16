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
                $process.StandardInput.WriteLine([Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr))
            } catch [IO.IOException] {
                # The checker may have already exited with its dependency error.
            } finally {
                [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
                $process.StandardInput.Close()
            }
        }
        $process.WaitForExit()
        if ($process.ExitCode -ne 0) { Write-Warning "Command exited with status $($process.ExitCode)." }
    } finally {
        $process.Dispose()
    }
}

function Invoke-ProfileCheck {
    param([switch] $SyntaxOnly)
    $profile = Read-Host 'Paste VLESS URI or HTTPS subscription (hidden)' -AsSecureString
    try {
        $argumentLine = ''
        if ($SyntaxOnly) { $argumentLine = '--syntax-only' }
        Start-ConsoleProcess -File $profileCheck -ArgumentLine $argumentLine -Profile $profile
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
    $router = Read-Host 'Router address [192.168.1.1]'
    $port = Read-Host 'SSH port [22]'
    $login = Read-Host 'Router SSH login [admin]'
    if (!$router) { $router = '192.168.1.1' }
    if (!$port) { $port = '22' }
    if (!$login) { $login = 'admin' }
    if ($router -notmatch '^[A-Za-z0-9][A-Za-z0-9.-]*$' -or $login -notmatch '^[A-Za-z0-9_][A-Za-z0-9_.-]*$' -or
        $port -notmatch '^[0-9]{1,5}$' -or [int]$port -lt 1 -or [int]$port -gt 65535) {
        throw 'Invalid router address, login or port.'
    }
    $payload = [Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $root 'router-stage.sh')))
    $routing = ''
    if ($Operation -eq 'routes') {
        $export = (Invoke-Route export) -join "`n"
        if ($LASTEXITCODE -ne 0 -or !$export) { throw 'Route export failed.' }
        $routing = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($export))
    }
    $remoteCommand = 'exec /opt/bin/sh -c "printf ''%s'' ''{0}'' | base64 -d | /opt/bin/sh -s -- ''{1}'' ''{2}''"' -f $payload, $Operation, $routing
    $arguments = @(
        '-tt', '-F', 'none', '-p', $port,
        '-o', 'StrictHostKeyChecking=ask', '-o', 'UpdateHostKeys=no',
        '-o', 'PubkeyAuthentication=no', '-o', 'PreferredAuthentications=keyboard-interactive,password',
        '-o', 'NumberOfPasswordPrompts=1', '-o', 'ConnectTimeout=8', "$login@$router", $remoteCommand
    )
    $argumentLine = ($arguments | ForEach-Object { Quote-WindowsArgument $_ }) -join ' '
    Start-ConsoleProcess -File $ssh.Source -ArgumentLine $argumentLine
}

while ($true) {
    Write-Host @'

1  Prepare USB
2  Check VLESS URI or subscription format
3  Test an HTTPS connection through VLESS
4  Stage a key or subscription over SSH
5  Show routing rules
6  Add an editable rule
7  Delete an editable rule
8  Stage routing rules over SSH
0  Exit
'@
    try {
        switch (Read-Host 'Select') {
            '1' { & (Join-Path $root 'prepare-windows.ps1') }
            '2' { Invoke-ProfileCheck -SyntaxOnly }
            '3' { Invoke-ProfileCheck }
            '4' { Send-RouterDraft profile }
            '5' { Invoke-Route show }
            '6' {
                $fields = (Read-Host 'ID, target and match (example: example direct domain:example.org)').Trim() -split '\s+'
                if ($fields.Length -ne 3) { throw 'Enter three fields.' }
                Invoke-Route add $fields[0] $fields[1] $fields[2]
            }
            '7' { Invoke-Route remove (Read-Host 'Editable rule ID') }
            '8' { Send-RouterDraft routes }
            '0' { return }
            default { Write-Host 'Choose an item from the menu.' }
        }
    } catch { Write-Warning $_.Exception.Message }
}

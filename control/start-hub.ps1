#Requires -Version 5.1
[CmdletBinding()]
param(
    [int]$Port = 18800,
    [switch]$Background,
    [switch]$NoOpen,
    [switch]$Stop,
    [switch]$Status
)
$ErrorActionPreference = 'Stop'
$ControlRoot = $PSScriptRoot
$Server = Join-Path $ControlRoot 'hub_server.py'
$Ui = Join-Path $ControlRoot 'ui\index.html'
$StateRoot = 'J:\tmp\feixun-control-hub'
$LogFile = Join-Path $StateRoot 'hub.log'
$PidFile = Join-Path $StateRoot 'hub.pid'
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Write-Info([string]$Message) { Write-Host ('  ' + $Message) }
function Write-ErrorLine([string]$Message) { Write-Host ('[错误] ' + $Message) -ForegroundColor Red }
function Write-Ok([string]$Message) { Write-Host ('[完成] ' + $Message) -ForegroundColor Green }
function Read-PidInfo {
    if (!(Test-Path -LiteralPath $PidFile)) { return $null }
    try {
        $text = [IO.File]::ReadAllText($PidFile, $Utf8NoBom)
        return ($text | ConvertFrom-Json)
    } catch { return $null }
}
function Write-PidInfo([int]$ProcessId, [int]$ListenPort, [string]$Token) {
    if (!(Test-Path -LiteralPath $StateRoot)) { New-Item -ItemType Directory -Path $StateRoot -Force | Out-Null }
    $record = [ordered]@{ pid=$ProcessId; port=$ListenPort; token=$Token; startedAt=(Get-Date).ToUniversalTime().ToString('o') }
    [IO.File]::WriteAllText($PidFile, ($record | ConvertTo-Json -Compress), $Utf8NoBom)
}
function Resolve-Python {
    $candidates = @(
        [pscustomobject]@{ Exe='py.exe'; Prefix=@('-3.11') },
        [pscustomobject]@{ Exe='py.exe'; Prefix=@('-3') },
        [pscustomobject]@{ Exe='python.exe'; Prefix=@() },
        [pscustomobject]@{ Exe='python3.exe'; Prefix=@() }
    )
    foreach ($candidate in $candidates) {
        $cmd = Get-Command $candidate.Exe -ErrorAction SilentlyContinue
        if (!$cmd) { continue }
        try {
            $major = (& $cmd.Source @($candidate.Prefix) -c 'import sys; print(sys.version_info[0])' 2>$null | Out-String).Trim()
            if ($major -eq '3') { return [pscustomobject]@{ Exe=$cmd.Source; Prefix=@($candidate.Prefix) } }
        } catch { }
    }
    return $null
}
function Test-Port([int]$ListenPort) {
    $client = New-Object Net.Sockets.TcpClient
    try {
        $async = $client.BeginConnect('127.0.0.1', $ListenPort, $null, $null)
        if ($async.AsyncWaitHandle.WaitOne(700)) { $client.EndConnect($async); return $true }
        return $false
    } catch { return $false } finally { $client.Close() }
}
function Test-ProcessAlive([int]$ProcessId) {
    return $null -ne (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue)
}
function Invoke-Shutdown([object]$Info) {
    try {
        $request = [Net.HttpWebRequest]::Create("http://127.0.0.1:$($Info.port)/api/shutdown")
        $request.Method = 'POST'
        $request.Timeout = 4000
        $request.ContentType = 'application/json'
        $request.Headers.Add('X-Hub-Token', [string]$Info.token)
        $bytes = $Utf8NoBom.GetBytes('{}')
        $request.ContentLength = $bytes.Length
        $stream = $request.GetRequestStream()
        try { $stream.Write($bytes, 0, $bytes.Length) } finally { $stream.Dispose() }
        $response = $request.GetResponse()
        $response.Dispose()
        return $true
    } catch { return $false }
}
function Start-HubProcess([object]$Python, [string]$Token) {
    $args = @()
    $args += $Python.Prefix
    $args += @($Server, '--host', '127.0.0.1', '--port', [string]$Port, '--token', $Token, '--log-file', $LogFile)
    $quoted = @($args | ForEach-Object {
        $value = [string]$_
        if ($value -match '[\s"]') { '"' + $value.Replace('"', '\"') + '"' } else { $value }
    }) -join ' '
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $Python.Exe
    $psi.Arguments = $quoted
    $psi.UseShellExecute = $true
    $psi.WindowStyle = [Diagnostics.ProcessWindowStyle]::Hidden
    return [Diagnostics.Process]::Start($psi)
}

if ($Port -lt 1024 -or $Port -gt 65535) {
    Write-ErrorLine '端口必须在 1024–65535 之间。'
    exit 2
}
if (!(Test-Path -LiteralPath $Server) -or !(Test-Path -LiteralPath $Ui)) {
    Write-ErrorLine '缺少 control\hub_server.py 或 control\ui\index.html。'
    exit 2
}

if ($Status) {
    $info = Read-PidInfo
    if ($info -and (Test-ProcessAlive ([int]$info.pid)) -and (Test-Port ([int]$info.port))) {
        Write-Host "运行中：http://127.0.0.1:$($info.port)/（PID $($info.pid)）"
    } else {
        Write-Host '未运行：没有可用的总控工作台进程。'
    }
    exit 0
}

if ($Stop) {
    $info = Read-PidInfo
    if (!$info) {
        Write-Host '未运行：没有 hub.pid。'
        exit 0
    }
    $graceful = Invoke-Shutdown $info
    $proc = Get-Process -Id ([int]$info.pid) -ErrorAction SilentlyContinue
    if ($proc) {
        for ($i = 0; $i -lt 20; $i++) {
            Start-Sleep -Milliseconds 250
            $proc = Get-Process -Id ([int]$info.pid) -ErrorAction SilentlyContinue
            if (!$proc) { break }
        }
        if ($proc) {
            try { Stop-Process -Id ([int]$info.pid) -Force -ErrorAction Stop; Write-Info "优雅停止未完成，已结束 PID $($info.pid)。" }
            catch { Write-ErrorLine "无法结束 PID $($info.pid)：$($_.Exception.Message)"; exit 1 }
        }
    }
    if (Test-Path -LiteralPath $PidFile) { Remove-Item -LiteralPath $PidFile -Force -ErrorAction SilentlyContinue }
    if ($graceful) { Write-Ok '总控工作台已优雅停止。' } else { Write-Ok '总控工作台进程已清理。' }
    exit 0
}

$python = Resolve-Python
if (!$python) { Write-ErrorLine '未找到 Python 3.11/3。'; exit 2 }
$existing = Read-PidInfo
if ($existing -and (Test-ProcessAlive ([int]$existing.pid)) -and (Test-Port ([int]$existing.port))) {
    Write-Host "总控工作台已在运行：http://127.0.0.1:$($existing.port)/"
    if (!$NoOpen) { Start-Process "http://127.0.0.1:$($existing.port)/" }
    exit 0
}
if (Test-Port $Port) { Write-ErrorLine "端口 $Port 已被占用。"; exit 3 }
if (!(Test-Path -LiteralPath $StateRoot)) { New-Item -ItemType Directory -Path $StateRoot -Force | Out-Null }
$token = ([guid]::NewGuid().ToString('N') + [guid]::NewGuid().ToString('N'))
$process = Start-HubProcess $python $token
$ready = $false
for ($i = 0; $i -lt 40; $i++) {
    Start-Sleep -Milliseconds 250
    if (Test-Port $Port) { $ready = $true; break }
}
if (!$ready) {
    Write-ErrorLine "启动失败，日志：$LogFile"
    if (Test-Path -LiteralPath $LogFile) { Get-Content -LiteralPath $LogFile -Tail 20 | ForEach-Object { Write-Host ('  ' + $_) } }
    exit 1
}
Write-PidInfo ([int]$process.Id) $Port $token
Write-Ok "总控工作台已启动：http://127.0.0.1:$Port/（PID $($process.Id)）"
Write-Info "日志：$LogFile"
Write-Info '停止：00-启动总控工作台.cmd -Stop 或 start-hub.ps1 -Stop'
if (!$NoOpen) { Start-Process "http://127.0.0.1:$Port/" }
if (!$Background) {
    try {
        while (Test-ProcessAlive ([int]$process.Id)) { Start-Sleep -Milliseconds 500 }
    } finally {
        if (Test-Path -LiteralPath $PidFile) { Remove-Item -LiteralPath $PidFile -Force -ErrorAction SilentlyContinue }
    }
}
exit 0

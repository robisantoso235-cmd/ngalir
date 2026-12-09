#requires -Version 5.1
<#
  pool-status.ps1 - status nyata pool rotasi UnlimitedCode (mode http-connect).

  Yang dicetak:
    1. tiap port usque 11001..1100N: listen atau tidak + baris terakhir log-nya
    2. 20 baris terakhir campus\logs\rotator.log
    3. jumlah exit IP unik dalam jendela 60 detik terakhir (dari probe rotator)
    4. health daemon UnlimitedCode (GET http://127.0.0.1:42988/health, token control.token)

  Catatan jujur soal /rotate:
    Di mode egress http-connect rotasi bawaan UnlimitedCode memang mati, jadi daemon
    selalu menulis "rotate disabled by config". Yang memutar IP adalah rotator.js di
    level CONNECT (round-robin device WARP), bukan daemon. Karena itu status rotasi
    harus dilihat di script ini, bukan di /status daemon.

  Contoh:
    powershell -ExecutionPolicy Bypass -File pool-status.ps1
    powershell -ExecutionPolicy Bypass -File pool-status.ps1 -Devices 4 -Probes 5
#>
[CmdletBinding()]
param(
  [int]$Devices = 4,
  [int]$BasePort = 11001,
  [int]$RotatorPort = 8899,
  [int]$ControlPort = 42988,
  [int]$Probes = 4,
  [int]$WindowSeconds = 60
)

$ErrorActionPreference = 'SilentlyContinue'
$localApp = $env:LOCALAPPDATA
if (-not $localApp) { $localApp = [Environment]::GetFolderPath('LocalApplicationData') }
$ucHome = Join-Path $localApp 'UnlimitedCode'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$logDir = Join-Path $here 'logs'
$rotatorLog = Join-Path $logDir 'rotator.log'
$rotatorStatus = Join-Path $here 'pool-status.json'
$historyFile = Join-Path $here 'ip-history.json'
$tokenPath = Join-Path $ucHome 'control.token'
$cfgPath = Join-Path $ucHome 'config.json'

function Write-Head([string]$t) {
  Write-Host ''
  Write-Host "== $t ==" -ForegroundColor Cyan
}
function Read-Json([string]$path) {
  $raw = [System.IO.File]::ReadAllText($path) -replace "^\uFEFF", ""
  return ($raw | ConvertFrom-Json)
}
function Write-NoBom([string]$path, [string]$text) {
  [System.IO.File]::WriteAllText($path, $text, (New-Object System.Text.UTF8Encoding($false)))
}
function Test-Port([int]$port) {
  $c = New-Object System.Net.Sockets.TcpClient
  try { $c.Connect('127.0.0.1', $port); $c.Close(); return $true } catch { return $false }
}
function Get-Trace([string]$proxy) {
  $r = & curl.exe -s -m 12 -x $proxy 'https://www.cloudflare.com/cdn-cgi/trace' 2>$null
  if (-not $r) { return $null }
  $ip = ($r | Select-String '^ip=' | Select-Object -First 1) -replace '^ip=|\r|\n', ''
  $warp = ($r | Select-String '^warp=' | Select-Object -First 1) -replace '^warp=|\r|\n', ''
  if (-not $ip) { return $null }
  return [pscustomobject]@{ ip = $ip; warp = $warp }
}

Write-Host ("UnlimitedCode pool status - {0}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
Write-Host ("  folder: {0}" -f $here)

# 1. device usque
Write-Head "1. device usque (port $BasePort..$($BasePort + $Devices - 1))"
$listen = 0
for ($i = 1; $i -le $Devices; $i++) {
  $port = $BasePort + $i - 1
  $isUp = Test-Port $port
  if ($isUp) { $listen++ }
  $line = "{0}device {1} port {2}: {3}" -f '  ', $i, $port, $(if ($isUp) { 'listen' } else { 'TIDAK listen' })
  Write-Host $line -ForegroundColor $(if ($isUp) { 'Green' } else { 'Red' })
  if (-not $isUp) {
    $errLog = Join-Path $logDir ("usque-{0}.err" -f $i)
    if (Test-Path $errLog) {
      $last = @(Get-Content $errLog -Tail 1 | Where-Object { $_ }) -join ''
      if ($last) { Write-Host ("      {0}" -f $last) -ForegroundColor DarkGray }
    }
  }
}
Write-Host ("  ringkas: {0}/{1} port listen" -f $listen, $Devices)

# 2. rotator.log
Write-Head "2. rotator.log (20 baris terakhir)"
if (Test-Path $rotatorLog) {
  Get-Content $rotatorLog -Tail 20 | ForEach-Object { Write-Host "  $_" -ForegroundColor DarkGray }
} else {
  Write-Host '  belum ada rotator.log' -ForegroundColor Yellow
}

# 3. exit IP unik dalam jendela 60 detik terakhir
Write-Head "3. exit IP unik ($WindowSeconds s terakhir)"
$history = @()
if (Test-Path $historyFile) {
  try { $history = @(Read-Json $historyFile) } catch { $history = @() }
}
if (Test-Port $RotatorPort) {
  for ($n = 1; $n -le $Probes; $n++) {
    $tr = Get-Trace "http://127.0.0.1:$RotatorPort"
    if ($tr) {
      $history += [pscustomobject]@{
        ts   = [long][DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
        t    = (Get-Date).ToString('o')
        ip   = $tr.ip
        warp = $tr.warp
        via  = 'rotator'
      }
      Write-Host ("  probe {0}: {1} warp={2}" -f $n, $tr.ip, $tr.warp) -ForegroundColor DarkGray
    } else {
      Write-Host ("  probe {0}: kosong (upstream/rotator error)" -f $n) -ForegroundColor Yellow
    }
  }
} else {
  Write-Host ("  rotator 127.0.0.1:{0} tidak listen - probe dilewati" -f $RotatorPort) -ForegroundColor Yellow
}
# simpan 15 menit terakhir supaya status tetap terbaca antar pemanggilan
$cut = [long][DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() - 900000
$history = @($history | Where-Object { $_.ts -and [long]$_.ts -ge $cut })
try { Write-NoBom $historyFile ($history | ConvertTo-Json -Depth 4) } catch { }
$windowStart = [long][DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() - ($WindowSeconds * 1000)
$recent = @($history | Where-Object { [long]$_.ts -ge $windowStart })
$uniq = @($recent | ForEach-Object { $_.ip } | Sort-Object -Unique)
$uniqV6 = @($uniq | Where-Object { $_ -match ':' }).Count
Write-Host ("  {0} IP unik dari {1} pengamatan ({2} IPv6)" -f $uniq.Count, $recent.Count, $uniqV6) `
  -ForegroundColor $(if ($uniq.Count -ge 2) { 'Green' } else { 'Yellow' })
if ($uniq.Count -gt 0) { Write-Host ("  daftar: {0}" -f ($uniq -join ', ')) }

# 4. daemon UnlimitedCode
Write-Head "4. daemon UnlimitedCode (127.0.0.1:$ControlPort)"
$token = ''
if (Test-Path $tokenPath) { $token = (Get-Content $tokenPath -Raw).Trim() }
$health = $null
try {
  $headers = @{}
  if ($token) { $headers['authorization'] = 'Bearer ' + $token }
  $health = Invoke-RestMethod -Uri ("http://127.0.0.1:{0}/health" -f $ControlPort) -Headers $headers -TimeoutSec 2
} catch { $health = $null }
if ($health) {
  Write-Host ("  health: OK (ok={0} version={1})" -f $health.ok, $health.version) -ForegroundColor Green
} else {
  Write-Host '  health: TIDAK menjawab (daemon mati atau port beda)' -ForegroundColor Red
}
if (Test-Path $cfgPath) {
  try {
    $c = Read-Json $cfgPath
    Write-Host ("  egress: {0} -> {1}" -f $c.egress.mode, $c.egress.upstream)
    Write-Host ("  rotate.enabled: {0} - pesan daemon 'rotate disabled by config' itu normal;" -f $c.rotate.enabled) -ForegroundColor DarkGray
    Write-Host '                    yang memutar IP adalah rotator.js per CONNECT (bukan daemon).' -ForegroundColor DarkGray
  } catch { }
}
if (Test-Path $rotatorStatus) {
  try {
    $d = Read-Json $rotatorStatus
    Write-Host ("  rotator status: control={0} total={1} healthy={2} updated={3}" -f $d.control, $d.total, $d.healthy, $d.updated)
  } catch { }
}

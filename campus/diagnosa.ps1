#requires -Version 5.1
<#
  diagnosa.ps1 - baca-saja: tampilkan state sebenarnya (tanpa mengubah apa pun).

  Yang dicek:
    - SSID aktif dan profil yang seharusnya menurut aturan switcher
    - config.json vs campus\profiles\*.json (drift atau tidak)
    - daemon: /health, /status (egress + pool)
    - pool: rotator 8899, device usque (port + transport http2/quic)
    - jalur nyata: models.opencode.ai lewat proxy 42987, exit IP lewat trace
#>
[CmdletBinding()]
param([int]$TimeoutSec = 30)

$ErrorActionPreference = 'SilentlyContinue'
$localApp = $env:LOCALAPPDATA
if (-not $localApp) { $localApp = [Environment]::GetFolderPath('LocalApplicationData') }
$ucHome = Join-Path $localApp 'UnlimitedCode'
$cfgPath = Join-Path $ucHome 'config.json'
$tokenFile = Join-Path $ucHome 'control.token'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$profileDir = Join-Path $here 'profiles'
$rotatorPort = 8899
$proxy = 'http://127.0.0.1:42987'
$line = '------------------------------------------------------------'

function Section([string]$t) { Write-Host ''; Write-Host $t -ForegroundColor Cyan; Write-Host $line -ForegroundColor DarkGray }

function Test-Port([int]$port) {
  try {
    $c = New-Object System.Net.Sockets.TcpClient
    $ok = $c.ConnectAsync('127.0.0.1', $port).Wait(1200)
    $c.Close()
    return $ok
  } catch { return $false }
}

function Get-Ssid {
  $out = & netsh wlan show interfaces 2>$null
  foreach ($l in $out) { if ($l -match '^\s*SSID\s*:\s*(.+?)\s*$') { return $Matches[1] } }
  $p = Get-NetConnectionProfile 2>$null | Select-Object -First 1
  if ($p) { return [string]$p.Name }
  return ''
}

function Get-ConfigCanon([string]$path) {
  if (-not (Test-Path $path)) { return '<missing>' }
  try { $j = ([System.IO.File]::ReadAllText($path) -replace '^\uFEFF', '') | ConvertFrom-Json } catch { return '<invalid>' }
  $eg = $j.egress
  $parts = @(
    "listen=$($j.listen)",
    "control=$($j.control)",
    "allow=$((@($j.allow) | Sort-Object) -join ',')",
    "ports=$((@($j.allow_ports | ForEach-Object { [int]$_ }) | Sort-Object) -join ',')",
    "mode=$($eg.mode)",
    "upstream=$($eg.upstream)",
    "pool=$([int]$eg.pool_size)",
    "passthrough=$($eg.passthrough)",
    "fallback=$($eg.direct_fallback)",
    "rot=$($j.rotate.enabled)/$([int]$j.rotate.timeout_seconds)/$([int]$j.rotate.failure_cooldown_seconds)/$([int]$j.rotate.max_per_hour)/$([int]$j.rotate.max_per_day)",
    "limits=$([int]$j.limits.max_tunnels)/$([int]$j.limits.idle_timeout_seconds)/$([int]$j.limits.dial_timeout_seconds)"
  )
  return ($parts -join ';')
}

Write-Host ''
Write-Host 'UnlimitedCode - diagnosa (read-only)' -ForegroundColor Green
Write-Host ("  {0}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))

Section '1. SSID dan profil yang seharusnya'
$ssid = Get-Ssid
Write-Host ("  SSID       : {0}" -f $(if ($ssid) { $ssid } else { '(tidak terbaca)' }))
$want = if ($ssid -ieq 'UNDIPConnect') { 'campus' } else { 'home' }
# Pin manual (campus\manual.json) menang atas SSID, dan wifi-mode memperpanjangnya
# sendiri (sticky) selama config masih http-connect. Tanpa baris ini laporan
# diagnosa bisa bilang "seharusnya home" padahal pool kampus memang dipakai.
$pinPath = Join-Path $here 'manual.json'
$pin = $null
if (Test-Path $pinPath) {
  try {
    $pj = Get-Content $pinPath -Raw | ConvertFrom-Json
    if ([int64]$pj.until -gt [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) { $pin = $pj }
  } catch {}
}
if ($pin) {
  $untilLocal = [DateTimeOffset]::FromUnixTimeSeconds([int64]$pin.until).LocalDateTime
  Write-Host ("  pin manual : {0} s/d {1} (by {2})" -f $pin.profile, $untilLocal.ToString('HH:mm'), $(if ($pin.by) { $pin.by } else { 'manual' }))
  $want = [string]$pin.profile
}
Write-Host ("  seharusnya : {0}" -f $want)
Write-Host ("  state file : {0}" -f (Join-Path $here 'logs\wifi-mode.state.json'))
if (Test-Path (Join-Path $here 'logs\wifi-mode.state.json')) {
  $st = Get-Content (Join-Path $here 'logs\wifi-mode.state.json') -Raw | ConvertFrom-Json
  Write-Host ("  terakhir   : ssid='{0}' profil={1} ts={2}" -f $st.ssid, $st.profile, $st.ts)
}

Section '2. config.json vs profil'
$now = Get-ConfigCanon $cfgPath
$homeCanon = Get-ConfigCanon (Join-Path $profileDir 'home.json')
$campusCanon = Get-ConfigCanon (Join-Path $profileDir 'campus.json')
$which = 'lain'
if ($now -eq $homeCanon) { $which = 'home' }
elseif ($now -eq $campusCanon) { $which = 'campus' }
Write-Host ("  config sekarang : {0}" -f $which)
Write-Host ("  butuh restart   : {0}" -f $(if ($which -ne $want -and $want -ne 'campus') { 'ya (jalankan wifi-mode.ps1 -Once)' } else { 'tidak' }))
if ($which -eq 'lain') { Write-Host ("  canon: {0}" -f $now) -ForegroundColor Yellow }

Section '3. daemon'
$token = ''
try { $token = ([System.IO.File]::ReadAllText($tokenFile)).Trim() } catch {}
$health = $false
try { $health = [bool](Invoke-RestMethod -Uri 'http://127.0.0.1:42988/health' -TimeoutSec 2).ok } catch {}
Write-Host ("  /health : {0}" -f $health)
if ($health) {
  try {
    $s = Invoke-RestMethod -Uri 'http://127.0.0.1:42988/status' -Headers @{ authorization = "Bearer $token" } -TimeoutSec 3
    Write-Host ("  version : {0}  uptime={1}s" -f $s.version, $s.uptime_seconds)
    Write-Host ("  egress  : {0} -> {1}" -f $s.egress.mode, $s.egress.upstream)
    Write-Host ("  hop     : enabled={0} count={1} failures={2}" -f $s.hop.enabled, $s.hop.count, $s.hop.failures)
    if ($s.pool) { Write-Host ("  pool    : active_ip={0} size={1}" -f $s.pool.active_ip, $s.pool.size) }
  } catch { Write-Host '  /status tidak terbaca (token?)' -ForegroundColor Yellow }
}

Section '4. pool kampus'
Write-Host ("  rotator 127.0.0.1:{0} : {1}" -f $rotatorPort, $(if (Test-Port $rotatorPort) { 'listen' } else { 'mati' }))
$devs = @()
foreach ($p in (Get-CimInstance Win32_Process -Filter "Name = 'usque.exe'" 2>$null)) {
  $c = [string]$p.CommandLine
  if ($c -notmatch '-p\s+(\d+)') { continue }
  $port = [int]$Matches[1]
  if ($port -lt 11001 -or $port -gt 11099) { continue }
  $devs += [pscustomobject]@{ Port = $port; Http2 = ($c -match '--http2'); Conf = $(if ($c -match '-c\s+"?([^"]+?\.json)"?') { $Matches[1] } else { '' }) }
}
if ($devs.Count -eq 0) { Write-Host '  device usque            : tidak ada' }
foreach ($d in ($devs | Sort-Object Port)) {
  Write-Host ("  device port {0}         : listening={1} transport={2}" -f $d.Port, (Test-Port $d.Port), $(if ($d.Http2) { 'http2/TCP 443' } else { 'quic/UDP 443' }))
}
$burntPath = Join-Path $here 'warp\burnt.json'
$prefPath = Join-Path $here 'warp\prefixes.json'
$burntCount = 0
if (Test-Path $burntPath) {
  try {
    $bdoc = ([System.IO.File]::ReadAllText($burntPath) -replace '^\uFEFF', '') | ConvertFrom-Json
    $nowU = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    foreach ($p in $bdoc.prefixes.PSObject.Properties) { if ([int64]$p.Value -gt $nowU) { $burntCount++ } }
  } catch { }
}
Write-Host ("  blacklist prefix        : {0} aktif (warp\burnt.json)" -f $burntCount)
if (Test-Path $prefPath) {
  try {
    $pdoc = ([System.IO.File]::ReadAllText($prefPath) -replace '^\uFEFF', '') | ConvertFrom-Json
    foreach ($p in $pdoc.devices.PSObject.Properties) {
      Write-Host ("  device {0} prefix       : {1}" -f $p.Name, $p.Value.prefix)
    }
  } catch { }
}

Section '5. jalur nyata lewat proxy 127.0.0.1:42987'
$code = & curl.exe -s -m $TimeoutSec -x $proxy -o NUL -w '%{http_code}' 'https://models.opencode.ai/' 2>$null
Write-Host ("  models.opencode.ai : code={0}" -f $code)
if ($which -eq 'campus' -or $want -eq 'campus') {
  $tr = & curl.exe -s -m $TimeoutSec -x $proxy 'https://www.cloudflare.com/cdn-cgi/trace' 2>$null
  $ip = ($tr | Where-Object { $_ -match '^ip=' } | Select-Object -First 1) -replace '^ip=', ''
  $warp = ($tr | Where-Object { $_ -match '^warp=' } | Select-Object -First 1) -replace '^warp=', ''
  Write-Host ("  exit IP            : {0} warp={1}" -f $(if ($ip) { $ip } else { 'kosong' }), $warp)
  if ($ip -and $ip -notmatch ':') { Write-Host '  PERINGATAN: egress IPv4 (rotasi tidak mengganti IP provider)' -ForegroundColor Yellow }
}

Write-Host ''
Write-Host 'Tindakan:' -ForegroundColor Cyan
Write-Host '  drift / salah profil -> powershell -File campus\wifi-mode.ps1 -Once'
Write-Host '  pool kampus mati      -> powershell -File campus\pool-on.ps1 -Http2'
Write-Host '  prefix mentok / 429   -> powershell -File campus\recycle.ps1 -Slot N'
Write-Host ''

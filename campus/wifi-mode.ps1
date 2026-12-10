#requires -Version 5.1
<#
  wifi-mode.ps1 - satu-satunya pengatur profil UnlimitedCode menurut SSID.

  Aturan (satu sumber kebenaran: campus\profiles\*.json):
    - wifi biasa  : profil "home" = default config.example.json apa adanya.
                    egress masque (pool QUIC/HTTP3 in-process), rotate ON,
                    limits 128/300/10, pool_size 2, passthrough ON.
    - SSID kampus : profil "campus" = egress http-connect -> rotator.js 8899.
                    usque socks dijalankan dengan --http2 (MASQUE di atas
                    HTTP/2 + TCP 443), karena kampus memblokir data QUIC/UDP 443.
    - pool kampus tidak bisa hidup -> profil "campus-fallback" (egress direct),
      supaya opencode tidak menunggu rotator yang mati; pool dicoba lagi
      setiap PoolRetrySec detik.

  Bedanya dengan versi lama:
    - tidak hanya bereaksi saat SSID berubah; tiap interval state sebenarnya
      dibandingkan dengan profil yang seharusnya (config drift ikut dibetulkan).
    - config selalu ditulis dari campus\profiles\*.json (satu sumber kebenaran),
      bukan object ad-hoc yang membuang default repo.
    - setelah mengganti profil selalu ada verifikasi (health, /status, models
      lewat proxy 42987, exit IP lewat www.cloudflare.com untuk kampus).

  Contoh:
    powershell -ExecutionPolicy Bypass -File wifi-mode.ps1 -Once
    powershell -ExecutionPolicy Bypass -File wifi-mode.ps1 -Mode campus -Once
    wifi-mode.cmd                      (watcher background, interval 15 s)

  Matikan watcher:
    powershell -NoProfile -Command "Get-CimInstance Win32_Process |
      ? { $_.CommandLine -match 'wifi-mode.ps1' } | % { Stop-Process -Id $_.ProcessId -Force }"
#>
[CmdletBinding()]
param(
  [ValidateSet('auto', 'campus', 'home')]
  [string]$Mode = 'auto',
  [int]$IntervalSec = 15,
  [switch]$Once,
  [switch]$Quiet,
  [string[]]$CampusSsid = @('UNDIPConnect'),
  [int]$Devices = 4,
  [int]$PoolRetrySec = 180
)

$ErrorActionPreference = 'SilentlyContinue'

$localApp = $env:LOCALAPPDATA
if (-not $localApp) { $localApp = [Environment]::GetFolderPath('LocalApplicationData') }
$ucHome = Join-Path $localApp 'UnlimitedCode'
$exe = Join-Path $ucHome 'unlimitedcode.exe'
$cfgPath = Join-Path $ucHome 'config.json'
$tokenFile = Join-Path $ucHome 'control.token'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$profileDir = Join-Path $here 'profiles'
$logDir = Join-Path $here 'logs'
$logFile = Join-Path $logDir 'wifi-mode.log'
$stateFile = Join-Path $logDir 'wifi-mode.state.json'
$pinFile = Join-Path $here 'manual.json'
$rotatorPort = 8899
$proxy = 'http://127.0.0.1:42987'

New-Item -ItemType Directory -Force -Path $logDir | Out-Null

function Write-Log([string]$text) {
  $line = ('{0} {1}' -f (Get-Date -Format 'yyyy-MM-ddTHH:mm:ss'), $text)
  [System.IO.File]::AppendAllText($logFile, $line + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
  if (-not $Quiet) { Write-Host $line }
}

function Get-Ssid {
  $out = & netsh wlan show interfaces 2>$null
  foreach ($line in $out) {
    if ($line -match '^\s*SSID\s*:\s*(.+?)\s*$') { return $Matches[1] }
  }
  $prof = Get-NetConnectionProfile 2>$null | Select-Object -First 1
  if ($prof) { return [string]$prof.Name }
  return ''
}

function Test-CampusSsid([string]$ssid) {
  foreach ($p in $CampusSsid) {
    if ([string]::IsNullOrWhiteSpace($p)) { continue }
    if ($p.Contains('*')) { if ($ssid -like $p) { return $true } }
    elseif ($ssid -ieq $p) { return $true }
  }
  return $false
}

function Test-Port([int]$port) {
  try {
    $c = New-Object System.Net.Sockets.TcpClient
    $ok = $c.ConnectAsync('127.0.0.1', $port).Wait(1200)
    $c.Close()
    return $ok
  } catch { return $false }
}

function Get-Token {
  try { return ([System.IO.File]::ReadAllText($tokenFile)).Trim() } catch { return '' }
}

function Get-ControlURL {
  try {
    $cfg = [System.IO.File]::ReadAllText($cfgPath) -replace '^\uFEFF', '' | ConvertFrom-Json
    $raw = [string]$cfg.control
    if ($raw) { if ($raw -like 'http*') { return $raw.TrimEnd('/') } else { return "http://$raw" } }
  } catch {}
  return 'http://127.0.0.1:42988'
}

function Test-DaemonHealth {
  try { return [bool](Invoke-RestMethod -Uri "$(Get-ControlURL)/health" -TimeoutSec 1).ok } catch { return $false }
}

function Get-DaemonStatus {
  try { return Invoke-RestMethod -Uri "$(Get-ControlURL)/status" -Headers @{ authorization = "Bearer $(Get-Token)" } -TimeoutSec 3 } catch { return $null }
}

# Device usque yang sedang jalan dibaca dari command line-nya sendiri, supaya
# port dan file kredensial yang dipakai persis sama dengan yang diluncurkan pool-on.ps1.
function Get-UsqueDevices {
  $list = @()
  foreach ($p in (Get-CimInstance Win32_Process -Filter "Name = 'usque.exe'" 2>$null)) {
    $cmd = [string]$p.CommandLine
    if ($cmd -notmatch 'socks') { continue }
    if ($cmd -notmatch '-p\s+(\d+)') { continue }
    $port = [int]$Matches[1]
    if ($port -lt 11001 -or $port -gt 11099) { continue }
    $list += [pscustomobject]@{ Pid = [int]$p.ProcessId; Port = $port; Http2 = ($cmd -match '--http2') }
  }
  return @($list | Sort-Object Port)
}

function Get-PoolState {
  $devs = @(Get-UsqueDevices)
  $http2 = ($devs.Count -gt 0)
  foreach ($d in $devs) { if (-not $d.Http2) { $http2 = $false } }
  return [pscustomobject]@{
    rotator = (Test-Port $rotatorPort)
    devices = $devs.Count
    http2   = $http2
    healthy = ((Test-Port $rotatorPort) -and $devs.Count -gt 0 -and $http2)
  }
}

# ---------------------------------------------------------------------------
# config: satu sumber kebenaran = campus\profiles\*.json (UTF-8 tanpa BOM)
# ---------------------------------------------------------------------------
function Read-JsonFile([string]$path) {
  $raw = [System.IO.File]::ReadAllText($path) -replace '^\uFEFF', ''
  return ($raw | ConvertFrom-Json)
}

function Get-ConfigCanon([string]$path) {
  if (-not (Test-Path $path)) { return '<missing>' }
  try { $j = Read-JsonFile $path } catch { return '<invalid>' }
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

function Write-Profile([string]$name) {
  $src = Join-Path $profileDir "$name.json"
  if (-not (Test-Path $src)) { Write-Log "  profil tidak ada: $src"; return $false }
  $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
  $bk = Join-Path $here "backup-egress-$stamp"
  New-Item -ItemType Directory -Force -Path $bk | Out-Null
  if (Test-Path $cfgPath) { Copy-Item $cfgPath (Join-Path $bk 'config.json') -Force }
  $obj = Read-JsonFile $src
  $json = $obj | ConvertTo-Json -Depth 8
  [System.IO.File]::WriteAllText($cfgPath, $json, (New-Object System.Text.UTF8Encoding($false)))
  try { $null = Read-JsonFile $cfgPath } catch { Write-Log '  GAGAL: config.json tidak valid setelah ditulis'; return $false }
  Write-Log "  config <- profiles\$name.json (backup campus\backup-egress-$stamp)"
  return $true
}

# Restart daemon sambil mempertahankan --parent-pid milik proses sebelumnya,
# supaya daemon tetap ikut mati saat OpenCode ditutup.
function Restart-Daemon {
  $parent = ''
  $cur = Get-CimInstance Win32_Process -Filter "Name = 'unlimitedcode.exe'" 2>$null |
    Where-Object { $_.CommandLine -match '\bdaemon\b' } | Select-Object -First 1
  if ($cur -and ([string]$cur.CommandLine) -match '-parent-pid\s+(\d+)') { $parent = $Matches[1] }

  $ctl = Get-ControlURL
  $token = Get-Token
  try { Invoke-RestMethod -Method Post -Uri "$ctl/shutdown" -Headers @{ authorization = "Bearer $token" } -TimeoutSec 3 | Out-Null } catch {}
  for ($i = 0; $i -lt 25; $i++) {
    Start-Sleep -Milliseconds 200
    if (-not (Test-DaemonHealth)) { break }
  }
  Get-Process unlimitedcode -ErrorAction SilentlyContinue | Stop-Process -Force

  if (-not $parent) {
    $oc = Get-CimInstance Win32_Process -Filter "Name = 'opencode.exe'" 2>$null |
      Where-Object { $_.CommandLine -like '*serve --service*' } | Select-Object -First 1
    if (-not $oc) { $oc = Get-Process opencode -ErrorAction SilentlyContinue | Select-Object -First 1 }
    if ($oc) { $parent = "$($oc.ProcessId)" }
  }
  if (-not (Test-Path $exe)) { Write-Log '  daemon tidak bisa distart: unlimitedcode.exe tidak ada'; return $false }
  if (-not $parent) { Write-Log '  opencode tidak jalan; daemon akan dinyalakan plugin saat request berikutnya'; return $false }

  $dargs = @('daemon', '-parent-pid', $parent)
  Start-Process -FilePath $exe -ArgumentList $dargs -WindowStyle Hidden `
    -RedirectStandardOutput (Join-Path $logDir 'daemon.out') `
    -RedirectStandardError (Join-Path $logDir 'daemon.err') | Out-Null
  for ($i = 0; $i -lt 80; $i++) {
    Start-Sleep -Milliseconds 250
    if (Test-DaemonHealth) { return $true }
  }
  return $false
}

function Ensure-Config([string]$profile) {
  $want = Get-ConfigCanon (Join-Path $profileDir "$profile.json")
  $now = Get-ConfigCanon $cfgPath
  if ($want -eq $now) { return $false }
  Write-Log "  config drift -> profil $profile"
  if (-not (Write-Profile $profile)) { return $false }
  if (Restart-Daemon) { Write-Log '  daemon restart ok' } else { Write-Log '  daemon belum menjawab /health' }
  return $true
}

# ---------------------------------------------------------------------------
# pool: usque socks (--http2) + rotator.js
# ---------------------------------------------------------------------------
function Stop-Pool {
  $killed = 0
  foreach ($p in @(Get-CimInstance Win32_Process -Filter "Name='usque.exe'" 2>$null | Where-Object { $_.CommandLine -match 'socks' })) {
    Stop-Process -Id $p.ProcessId -Force; $killed++
  }
  foreach ($p in @(Get-CimInstance Win32_Process -Filter "Name='node.exe'" 2>$null | Where-Object { $_.CommandLine -match 'rotator\.js' })) {
    Stop-Process -Id $p.ProcessId -Force; $killed++
  }
  Remove-Item (Join-Path $here 'pool-status.json') -Force
  if ($killed -gt 0) { Write-Log "  pool dihentikan ($killed proses)" } else { Write-Log '  pool sudah mati' }
}

function Start-Pool {
  $script = Join-Path $here 'pool-on.ps1'
  $out = Join-Path $logDir 'pool-on.last.out'
  $err = Join-Path $logDir 'pool-on.last.err'
  Remove-Item $out, $err -Force
  # -Quick: pool-on tidak menunggu verifikasi exit IP 3x45 s. Verifikasi tetap
  # dilakukan di sini lewat Get-PoolState + Test-Egress, dan supervisor
  # (pool-watch.ps1) yang menangani sisa heal. Tanpa -Quick, watcher SSID bisa
  # tertahan menit-menitan dan bentrok dengan pool-watch.
  Write-Log "  pool-on.ps1 -Http2 -Quick -Devices $Devices (mulai)"
  $p = Start-Process -FilePath 'powershell.exe' -WindowStyle Hidden -PassThru `
    -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script, '-Http2', '-Quick', '-Devices', "$Devices") `
    -RedirectStandardOutput $out -RedirectStandardError $err
  $null = $p.WaitForExit(120000)
  if (-not $p.HasExited) { try { $p.Kill() } catch {} }
  # ExitCode Start-Process kadang kosong walau proses sudah selesai; bukti yang
  # dipakai adalah state pool yang benar-benar listen dan memakai http2.
  $pool = Get-PoolState
  Write-Log ("  pool-on selesai: rotator={0} device={1} http2={2} (log: logs\pool-on.last.out)" -f $pool.rotator, $pool.devices, $pool.http2)
  return $pool.healthy
}

# ---------------------------------------------------------------------------
# verifikasi
# ---------------------------------------------------------------------------
function Test-Egress([string]$profile) {
  if (-not (Test-DaemonHealth)) { Write-Log '  verifikasi: daemon tidak hidup, dilewati'; return }
  $st = Get-DaemonStatus
  if ($st) { Write-Log ("  /status egress={0} upstream={1}" -f $st.egress.mode, $st.egress.upstream) }
  $code = (& curl.exe -s -m 45 -x $proxy -o NUL -w '%{http_code}' 'https://models.opencode.ai/' 2>$null)
  Write-Log "  models.opencode.ai lewat proxy: code=$code"
  if ($profile -eq 'campus') {
    $tr = & curl.exe -s -m 30 -x $proxy 'https://www.cloudflare.com/cdn-cgi/trace' 2>$null
    $ip = ($tr | Where-Object { $_ -match '^ip=' } | Select-Object -First 1) -replace '^ip=', ''
    $warp = ($tr | Where-Object { $_ -match '^warp=' } | Select-Object -First 1) -replace '^warp=', ''
    if ($ip) { Write-Log ("  exit IP: {0} warp={1}" -f $ip, $warp) }
    else { Write-Log '  exit IP: kosong (trace lewat proxy gagal)' }
  } elseif ($st) {
    Write-Log ("  pool active_ip={0}" -f $st.pool.active_ip)
  }
}

# ---------------------------------------------------------------------------
# state
# ---------------------------------------------------------------------------
function Read-State {
  $s = [pscustomobject]@{ ssid = ''; profile = ''; lastPoolAttempt = 0; lastPoolOk = $false; lastPoolMode = '' }
  if (Test-Path $stateFile) {
    try {
      $j = Get-Content $stateFile -Raw | ConvertFrom-Json
      if ($j.ssid) { $s.ssid = [string]$j.ssid }
      if ($j.profile) { $s.profile = [string]$j.profile }
      if ($j.lastPoolAttempt) { $s.lastPoolAttempt = [int64]$j.lastPoolAttempt }
      if ($null -ne $j.lastPoolOk) { $s.lastPoolOk = [bool]$j.lastPoolOk }
      if ($j.lastPoolMode) { $s.lastPoolMode = [string]$j.lastPoolMode }
    } catch {}
  }
  return $s
}

# Pin manual dari UI (campus\manual.json): selama belum kedaluwarsa, profil ini
# menang atas SSID supaya tombol "switch" di TUI tidak dibalikkan watcher <= 15 s.
function Read-Pin {
  if (-not (Test-Path $pinFile)) { return $null }
  try {
    $j = Get-Content $pinFile -Raw | ConvertFrom-Json
    $until = [int64]$j.until
    if ($until -gt 0 -and $until -le [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) {
      # Sticky: pin hanya alat untuk MEMAKSA pilihan, bukan untuk MEMATIKAN pool.
      # Kalau pool kampus memang sedang jalan dan sehat, perpanjang sendiri -
      # jangan bongkar pool tiap 30 menit hanya karena SSID bernama lain.
      # Kalau pool mati/rotator tidak menjawab, perilaku lama tetap berlaku:
      # pin dilepas dan profil kembali mengikuti SSID.
      $sticky = $false
      if ($Mode -eq 'auto' -and $j.profile -like 'campus*') {
        # Patokan: config yang sedang dipakai. Kalau egress = http-connect,
        # pool kampus memang jalur trafik sekarang - jangan dibongkar hanya
        # karena timer pin habis. (Pool-watch sendiri yang menurunkan profil
        # ke campus-fallback/direct kalau pool benar-benar mati.)
        try {
          if (Test-Path $cfgPath) {
            $cfgNow = Read-JsonFile $cfgPath
            $sticky = ($cfgNow.egress.mode -eq 'http-connect')
          }
        } catch {}
      }
      if ($sticky) {
        $untilBaru = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() + 1800
        $doc = [ordered]@{ profile = [string]$j.profile; until = $untilBaru; by = 'sticky'; at = (Get-Date).ToString('o') }
        [System.IO.File]::WriteAllText($pinFile, ($doc | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($false)))
        Write-Log ('  pin {0} habis tapi pool sehat - diperpanjang 30 menit (sticky)' -f $j.profile)
        return [pscustomobject]@{ profile = [string]$j.profile; until = $untilBaru; by = 'sticky' }
      }
      Remove-Item $pinFile -Force
      Write-Log ('  pin manual {0} kedaluwarsa - kembali mengikuti SSID' -f $j.profile)
      return $null
    }
    if ($j.profile) { return [pscustomobject]@{ profile = [string]$j.profile; until = $until; by = [string]$j.by } }
  } catch {}
  return $null
}

function Save-State($ssid, [string]$profile) {
  $j = [pscustomobject]@{
    ssid            = $ssid
    profile         = $profile
    lastPoolAttempt = $script:lastPoolAttempt
    lastPoolOk      = [bool]$script:lastPoolOk
    lastPoolMode    = [string]$script:lastPoolMode
    ts              = (Get-Date).ToString('o')
  }
  [System.IO.File]::WriteAllText($stateFile, ($j | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($false)))
}

if (-not (Test-Path $profileDir)) { New-Item -ItemType Directory -Force -Path $profileDir | Out-Null }

# Watcher: cukup satu instance. -Once selalu boleh jalan.
if (-not $Once) {
  $self = $PID
  $others = @()
  foreach ($p in (Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" 2>$null)) {
    $c = [string]$p.CommandLine
    if ($p.ProcessId -ne $self -and $c -match 'wifi-mode\.ps1' -and $c -notmatch '-Once') { $others += $p.ProcessId }
  }
  if ($others.Count -gt 0) {
    Write-Log "watcher sudah jalan (pid $($others -join ',')) - instance baru berhenti"
    exit 0
  }
}

$script:lastPoolAttempt = 0
$script:lastPoolOk = $false
$script:lastPoolMode = ''
$state = Read-State
$script:lastPoolAttempt = $state.lastPoolAttempt
$script:lastPoolOk = $state.lastPoolOk
$script:lastPoolMode = $state.lastPoolMode

$first = $true
$stateKey = ''
while ($true) {
  $ssid = Get-Ssid
  $pin = Read-Pin
  if ($pin) { $want = $pin.profile }
  elseif ($Mode -eq 'auto') { $want = if (Test-CampusSsid $ssid) { 'campus' } else { 'home' } }
  else { $want = $Mode }

  if ($first) {
    Write-Log "mulai: mode=$Mode ssid='$ssid' target=$want interval=${IntervalSec}s"
    $first = $false
  }

  $key = "$ssid|$want|$($pin.until)"
  $fresh = ($key -ne $stateKey)
  if ($fresh) {
    if ($pin) { Write-Log ("ssid='{0}' -> profil {1} (pin manual s/d {2})" -f $ssid, $want, [DateTimeOffset]::FromUnixTimeSeconds($pin.until).LocalDateTime.ToString('HH:mm')) }
    else { Write-Log "ssid='$ssid' -> profil $want" }
  }
  $stateKey = $key
  $changed = $false

  if (-not $ssid -and $Mode -eq 'auto') {
    if ($fresh) { Write-Log '  ssid tidak terbaca (wifi putus / pindah) - tidak ada perubahan' }
  }
  elseif ($want -eq 'home') {
    $changed = Ensure-Config 'home'
    $pool = Get-PoolState
    if ($pool.devices -gt 0 -or $pool.rotator) { Stop-Pool }
    if ($changed -or $Once) { Test-Egress 'home' }
    if ($changed -or $fresh -or $Once) { Save-State $ssid 'home' }
  }
  else {
    $pool = Get-PoolState
    if ($pool.healthy) {
      if ($fresh) { Write-Log ("  pool siap: rotator=1 device={0} http2=1" -f $pool.devices) }
      $changed = Ensure-Config 'campus'
      if ($changed -or $Once) { Test-Egress 'campus' }
      $script:lastPoolOk = $true
      $script:lastPoolMode = 'http2'
      if ($changed -or $fresh -or $Once) { Save-State $ssid 'campus' }
    } else {
      $age = [int64](([DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) - $script:lastPoolAttempt)
      $canRetry = ($age -ge $PoolRetrySec)
      if ($fresh) { Write-Log ("  pool belum siap: rotator={0} device={1} http2={2}" -f $pool.rotator, $pool.devices, $pool.http2) }
      if ($canRetry) {
        $script:lastPoolAttempt = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        $ok = Start-Pool
        $pool = Get-PoolState
        $script:lastPoolOk = ($ok -and $pool.healthy)
        $script:lastPoolMode = if ($script:lastPoolOk) { 'http2' } else { 'fallback' }
        if ($script:lastPoolOk) {
          $changed = Ensure-Config 'campus'
          Test-Egress 'campus'
        } else {
          Write-Log '  pool gagal -> profil campus-fallback (direct) supaya opencode tetap jalan'
          $changed = Ensure-Config 'campus-fallback'
          Test-Egress 'campus-fallback'
        }
      }
      elseif (-not $script:lastPoolOk) {
        $changed = Ensure-Config 'campus-fallback'
      }
      if ($changed -or $fresh) { Save-State $ssid $(if ($script:lastPoolOk) { 'campus' } else { 'campus-fallback' }) }
    }
  }

  if ($Once) { break }
  Start-Sleep -Seconds $IntervalSec
}

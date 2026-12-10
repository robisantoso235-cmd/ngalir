#requires -Version 5.1
<#
  pool-watch.ps1 - penjaga pool WARP kampus (usque SOCKS + rotator 8899).

  Kenapa ada:
    Mode campus menaruh daemon UnlimitedCode di http-connect -> 127.0.0.1:8899.
    Begitu rotator atau usque mati (pool-on kena timeout, recycle, device drop,
    SSID pindah lalu balik), daemon tidak punya upstream lagi dan OpenCode
    menerima
        ERR_PROXY_TUNNEL: Proxy refused to open a tunnel: 502 Bad Gateway
    berulang sampai attempt habis. Dulu tidak ada yang menyalakan pool kembali:
    wifi-mode.ps1 hanya bertindak saat SSID berubah / saat dia sendiri jalan.

  Tugasnya (tiap IntervalSec detik, hanya kalau profilnya kampus):
    1. rotator 8899 mati, device masih hidup  -> rotator dinyalakan lagi (cepat)
    2. semua device mati                      -> start paralel / pool-on detached
    3. satu device 1100N mati                 -> start ulang device itu (kunci sama)
    4. device tetap mati setelah 2 percobaan  -> recycle.ps1 -Slot N (kunci baru,
                                                 IP baru masuk ke slot yang sama)
    5. device hidup tapi keluar IPv4 / prefix
       sama dengan device lain / prefix masuk
       blacklist                              -> recycle slot itu (device rusak)
    6. pool mati > FallbackAfterSec           -> config campus-fallback (direct)
                                                 supaya tidak ada 502 sama sekali,
                                                 balik ke campus setelah pool sehat
    7. tiap RecycleAfterMin menit             -> recycle satu slot yang TIDAK
                                                 sedang dipakai tunnel, jadi IP
                                                 berganti sendiri dan tidak
                                                 pernah "habis" di 4 IP awal.

  State (tries/prefix/fallback) disimpan di pool-watch-state.json supaya
  `pool-watch.ps1 -Once` idempoten: menjalankannya dua kali tidak membunuh
  device yang baru saja distart dan tidak menggandakan rotator.

  Pemakaian:
    powershell -NoProfile -ExecutionPolicy Bypass -File pool-watch.ps1
    powershell ... -File pool-watch.ps1 -Once            # satu putaran, untuk tes
    powershell ... -File pool-watch.ps1 -RecycleAfterMin 0   # tanpa recycle otomatis

  Autostart: scheduled task "NGALIR-PoolWatch" (onlogon) atau
  %APPDATA%\...\Startup\NGALIR-PoolWatch.cmd lewat pool-watch.vbs (tanpa jendela).
#>
[CmdletBinding()]
param(
  [int]$IntervalSec = 5,
  [int]$Devices = 4,
  [int]$BasePort = 11001,
  [int]$RotatorPort = 8899,
  [int]$ControlPort = 8898,
  [int]$PoolCooldownSec = 40,
  [int]$SlotCooldownSec = 15,
  [int]$StartGraceSec = 10,
  [int]$StartWaitMs = 4000,
  [int]$FallbackAfterSec = 75,
  # 15 s sehat + tick 5 s = kembali ke campus <= 20 s setelah pool hidup.
  [int]$RecoverAfterSec = 15,
  [int]$RecycleAfterMin = 240,
  # Cek tiap upstream (CONNECT sungguhan ke cloudflare.com). 15 s = 23.040
  # tunnel/hari untuk 4 device; 60 s memotongnya jadi 5.760 tanpa kehilangan
  # deteksi: device yang mati tetap ketahuan dari request user dan probe.
  [int]$KeepaliveSec = 60,
  # Batas recycle per jam (semua slot). Tanpa ini, prefix terbakar bisa memicu
  # puluhan recycle per jam; 4 cukup untuk memutar 4 slot sekali.
  [int]$RecycleMaxPerHour = 4,
  # Slot yang baru di-recycle tapi langsung dapat prefix terbakar lagi tidak
  # langsung di-recycle ulang: pakai dulu sekian menit (putus roulette).
  [int]$BlacklistHoldMin = 20,
  # healthy=0 lebih lama dari ini -> tulis ALERT.txt + notifikasi + snapshot.
  [int]$AlertAfterSec = 90,
  [int]$ProbeEverySec = 30,
  [int]$ProbeTimeoutSec = 8,
  [int]$WedgeRestarts = 2,
  [switch]$Once,
  [switch]$NoFallback,
  [switch]$NoRecycle,
  [switch]$NoAlert,
  [switch]$TestAlert,
  [switch]$Quiet
)

$ErrorActionPreference = 'SilentlyContinue'

# Satu instance saja. Kalau sudah ada yang jalan, keluar diam-diam.
# -TestAlert hanya menulis alarm lalu keluar, jadi boleh jalan berdampingan
# dengan supervisor yang sedang aktif.
$mutex = New-Object System.Threading.Mutex($false, 'Local\NGALIR-PoolWatch')
if (-not $TestAlert -and -not $mutex.WaitOne(0)) {
  if (-not $Quiet) { Write-Host 'pool-watch: sudah ada instance lain' }
  exit 0
}

$localApp = $env:LOCALAPPDATA
if (-not $localApp) { $localApp = [Environment]::GetFolderPath('LocalApplicationData') }
$ucHome = Join-Path $localApp 'UnlimitedCode'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$tools = Join-Path $here 'tools'
$usque = Join-Path $tools 'usque.exe'
$warpDir = Join-Path $here 'warp'
$logDir = Join-Path $here 'logs'
$logFile = Join-Path $logDir 'pool-watch.log'
$stateFile = Join-Path $here 'pool-watch-state.json'
$cfgPath = Join-Path $ucHome 'config.json'
$exe = Join-Path $ucHome 'unlimitedcode.exe'
$pinPath = Join-Path $here 'manual.json'
$alertFile = Join-Path $here 'ALERT.txt'
$alertLog = Join-Path $logDir 'alerts.log'
$fallbackProfile = Join-Path $here 'profiles\campus-fallback.json'
$proxyUrl = 'http://127.0.0.1:42987'
$exePath = Join-Path $here 'recycle.ps1'
$poolOn = Join-Path $here 'pool-on.ps1'
$rotator = Join-Path $here 'rotator.js'
$statusFile = Join-Path $here 'pool-status.json'
$burntFile = Join-Path $warpDir 'burnt.json'
$prefixFile = Join-Path $warpDir 'prefixes.json'
# Antrean recycle pasca-/burn dari rotator.js. pool-watch memproses maksimal
# satu job per putaran: recycle slot korban (kunci baru -> IP baru), probe,
# lalu tulis hasil ke burn-done supaya rotator membersihkan cooldown.
$burnQueueDir = Join-Path $here 'burn-queue'
$burnDoneDir = Join-Path $here 'burn-done'
$burnGuardSec = 180          # jangan recycle slot yang baru saja direcycle
$burnRecycleTimeoutSec = 150 # batas tunggu recycle.ps1 menyelesaikan slot
$burnRetryMax = 2            # retry setelah percobaan pertama
$burnRetryDelaySec = 15
$burnMaxFileAgeMin = 60      # file queue/done lebih tua dari ini dibuang

New-Item -ItemType Directory -Force -Path $logDir | Out-Null

function Write-Log([string]$text) {
  $line = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + ' ' + $text
  try {
    if ((Test-Path $logFile) -and ((Get-Item $logFile).Length -gt 2MB)) {
      Move-Item $logFile ($logFile + '.1') -Force
    }
    [System.IO.File]::AppendAllText($logFile, $line + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
  } catch {}
  if (-not $Quiet) { Write-Host $line }
}

function Read-Json([string]$path) {
  if (-not (Test-Path $path)) { return $null }
  $raw = [System.IO.File]::ReadAllText($path) -replace '^\uFEFF', ''
  if (-not $raw.Trim()) { return $null }
  try { return ($raw | ConvertFrom-Json) } catch { return $null }
}

# Dua slot dengan `id` sama = satu record WARP dipakai dua device. Enroll/PATCH
# untuk slot kedua akan dijawab 401 Not authorized dan recycle berputar tanpa
# henti (pernah terjadi: warp-2 memakai id warp-1). Deteksi dini, cukup log.
function Test-DuplicateWarpIds {
  $seen = @{}
  foreach ($f in @(Get-ChildItem -Path $warpDir -Filter 'warp-*.json' -File -ErrorAction SilentlyContinue)) {
    if ($f.Name -notmatch '^warp-(\d+)\.json$') { continue }
    $slotNow = $Matches[1]
    $j = Read-Json $f.FullName
    if (-not $j -or -not $j.id) { continue }
    $idNow = [string]$j.id
    if ($seen.ContainsKey($idNow)) {
      $msg = "PERINGATAN: warp-{0}.json dan warp-{1}.json memakai id yang sama ({2}) - " -f $seen[$idNow], $slotNow, $idNow
      Write-Log ($msg + 'PATCH /reg akan dijawab 401 Not authorized; pulihkan id asli dari backup sebelum recycle')
    } else {
      $seen[$idNow] = $slotNow
    }
  }
}

function Write-NoBom([string]$path, [string]$text) {
  [System.IO.File]::WriteAllText($path, $text, (New-Object System.Text.UTF8Encoding($false)))
}

function Test-Port([int]$port) {
  $c = New-Object System.Net.Sockets.TcpClient
  try { $c.Connect('127.0.0.1', $port); $c.Close(); return $true }
  catch { return $false }
  finally { try { $c.Dispose() } catch {} }
}

function Wait-Port([int]$port, [int]$timeoutMs) {
  $deadline = [DateTime]::UtcNow.AddMilliseconds($timeoutMs)
  while ([DateTime]::UtcNow -lt $deadline) {
    if (Test-Port $port) { return $true }
    Start-Sleep -Milliseconds 200
  }
  return $false
}

function Get-Egress {
  $cfg = Read-Json $cfgPath
  if (-not $cfg) { return [pscustomobject]@{ mode = ''; upstream = ''; control = ''; token = '' } }
  $control = ''
  if ("$($cfg.control)" -match ':(\d+)$') { $control = $Matches[1] }
  return [pscustomobject]@{
    mode     = "$($cfg.egress.mode)"
    upstream = "$($cfg.egress.upstream)"
    control  = $control
    token    = ''
  }
}

function Get-PinProfile {
  $pin = Read-Json $pinPath
  if (-not $pin) { return '' }
  $until = 0
  try { $until = [int64]$pin.until } catch { $until = 0 }
  $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
  if ($until -gt 0 -and $until -lt $now) { return '' }
  return "$($pin.profile)"
}

function Get-Token {
  $tokenFile = Join-Path $ucHome 'control.token'
  if (-not (Test-Path $tokenFile)) { return '' }
  try { return (Get-Content $tokenFile -Raw).Trim() } catch { return '' }
}

function Test-DaemonHealth([int]$controlPort) {
  $token = Get-Token
  if (-not $token) { return $false }
  try {
    $r = Invoke-RestMethod -Uri "http://127.0.0.1:$controlPort/health" -Headers @{ authorization = "Bearer $token" } -TimeoutSec 2
    return [bool]$r.ok
  } catch { return $false }
}

function Get-DaemonState([int]$controlPort) {
  $token = Get-Token
  if (-not $token) { return $null }
  try {
    return Invoke-RestMethod -Uri "http://127.0.0.1:$controlPort/status" -Headers @{ authorization = "Bearer $token" } -TimeoutSec 3
  } catch { return $null }
}

function Get-RotatorState {
  try { return Invoke-RestMethod -Uri "http://127.0.0.1:$ControlPort/status" -TimeoutSec 2 } catch { return $null }
}

# Restart daemon sambil mempertahankan --parent-pid, persis wifi-mode.ps1.
function Restart-Daemon {
  $parent = ''
  $cur = Get-CimInstance Win32_Process -Filter "Name = 'unlimitedcode.exe'" 2>$null |
    Where-Object { $_.CommandLine -match '\bdaemon\b' } | Select-Object -First 1
  if ($cur -and ([string]$cur.CommandLine) -match '-parent-pid\s+(\d+)') { $parent = $Matches[1] }

  $eg = Get-Egress
  $ctl = if ($eg.control) { "http://127.0.0.1:$($eg.control)" } else { 'http://127.0.0.1:42988' }
  $token = Get-Token
  if ($token) {
    try { Invoke-RestMethod -Method Post -Uri "$ctl/shutdown" -Headers @{ authorization = "Bearer $token" } -TimeoutSec 3 | Out-Null } catch {}
  }
  for ($i = 0; $i -lt 25; $i++) {
    Start-Sleep -Milliseconds 200
    if (-not (Test-Port 42987)) { break }
  }
  Get-Process unlimitedcode -ErrorAction SilentlyContinue | Stop-Process -Force

  if (-not $parent) {
    $oc = Get-CimInstance Win32_Process -Filter "Name = 'opencode.exe'" 2>$null |
      Where-Object { $_.CommandLine -like '*serve --service*' } | Select-Object -First 1
    if (-not $oc) { $oc = Get-Process opencode -ErrorAction SilentlyContinue | Select-Object -First 1 }
    if ($oc) { $parent = "$($oc.ProcessId)" }
  }
  if (-not (Test-Path $exe)) { Write-Log '  daemon: unlimitedcode.exe tidak ada'; return $false }
  if (-not $parent) { Write-Log '  daemon: opencode tidak jalan, biarkan plugin yang menyalakan'; return $false }

  Start-Process -FilePath $exe -ArgumentList @('daemon', '-parent-pid', $parent) -WindowStyle Hidden `
    -RedirectStandardOutput (Join-Path $logDir 'daemon.out') `
    -RedirectStandardError (Join-Path $logDir 'daemon.err') | Out-Null
  $ctlPort = 42988
  if ($eg.control) { $ctlPort = [int]$eg.control }
  for ($i = 0; $i -lt 80; $i++) {
    Start-Sleep -Milliseconds 250
    if (Test-DaemonHealth $ctlPort) { return $true }
  }
  return $false
}

function Use-Profile([string]$name) {
  $src = Join-Path $here "profiles\$name.json"
  if (-not (Test-Path $src)) { Write-Log "  profil tidak ada: $src"; return $false }
  $obj = Read-Json $src
  if (-not $obj) { return $false }
  $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
  $bk = Join-Path $here "backup-egress-$stamp"
  New-Item -ItemType Directory -Force -Path $bk | Out-Null
  if (Test-Path $cfgPath) { Copy-Item $cfgPath (Join-Path $bk 'config.json') -Force }
  Write-NoBom $cfgPath ($obj | ConvertTo-Json -Depth 8)
  Write-Log "  config <- profiles\$name.json (backup campus\backup-egress-$stamp)"
  return $true
}

# ---------------------------------------------------------------------------
# state (persist supaya -Once idempoten dan umur percobaan tidak hilang)
# ---------------------------------------------------------------------------
$tries = @{}
$slotLast = @{}
$prefixes = @{}
$badProbe = @{}
$lastProbe = @{}
$fallbackActive = $false
$noPortTicks = 0
$rotatorAt = 0
# Riwayat mulai recycle (epoch) untuk batas RecycleMaxPerHour, dan hold per
# slot supaya slot yang langsung dapat prefix terbakar tidak di-recycle berulang.
$recycleTimes = @()
$blacklistHold = @{}
$alertSince = 0
$alertLastPopup = 0
$alertActive = $false
$healthyNow = 0
$budgetBypass = $false

$saved = Read-Json $stateFile
if ($saved) {
  if ($null -ne $saved.fallback) { $fallbackActive = [bool]$saved.fallback }
  if ($saved.tries) { foreach ($p in $saved.tries.PSObject.Properties) { $tries[[int]$p.Name] = [int]$p.Value } }
  if ($saved.slotLast) { foreach ($p in $saved.slotLast.PSObject.Properties) { $slotLast[[int]$p.Name] = [int64]$p.Value } }
  if ($saved.prefixes) {
    foreach ($p in $saved.prefixes.PSObject.Properties) {
      $prefixes[[int]$p.Name] = [pscustomobject]@{ prefix = "$($p.Value.prefix)"; ip = "$($p.Value.ip)"; at = "$($p.Value.at)" }
    }
  }
  if ($saved.badProbe) { foreach ($p in $saved.badProbe.PSObject.Properties) { $badProbe[[int]$p.Name] = [int]$p.Value } }
  if ($saved.lastProbe) { foreach ($p in $saved.lastProbe.PSObject.Properties) { $lastProbe[[int]$p.Name] = [int64]$p.Value } }
  if ($saved.noPortTicks) { $noPortTicks = [int]$saved.noPortTicks }
  if ($saved.rotatorAt) { $rotatorAt = [int64]$saved.rotatorAt }
  if ($saved.recycleTimes) { $recycleTimes = @($saved.recycleTimes | ForEach-Object { [int64]$_ }) }
  if ($saved.blacklistHold) { foreach ($p in $saved.blacklistHold.PSObject.Properties) { $blacklistHold[[int]$p.Name] = [int64]$p.Value } }
}

# ConvertTo-Json di PowerShell 5.1 menolak hashtable yang key-nya bukan string,
# padahal semua map runtime (tries/slotLast/prefixes/...) memakai key int.
# Tanpa konversi ini Save-State gagal diam-diam dan -Once tidak pernah idempoten.
function Convert-StringKeyMap($map) {
  $o = [ordered]@{}
  if ($map) { foreach ($k in @($map.Keys | Sort-Object)) { $o[[string]$k] = $map[$k] } }
  return $o
}

function Save-State {
  $doc = [ordered]@{
    fallback    = $fallbackActive
    at          = ([DateTime]::UtcNow.ToString('o'))
    tries       = Convert-StringKeyMap $tries
    slotLast    = Convert-StringKeyMap $slotLast
    prefixes    = Convert-StringKeyMap $prefixes
    badProbe    = Convert-StringKeyMap $badProbe
    lastProbe   = Convert-StringKeyMap $lastProbe
    noPortTicks = Convert-StringKeyMap $noPortTicks
    rotatorAt   = $rotatorAt
    recycleTimes = @($recycleTimes)
    blacklistHold = Convert-StringKeyMap $blacklistHold
  }
  $tmp = $stateFile + '.tmp'
  try {
    Write-NoBom $tmp ($doc | ConvertTo-Json -Depth 6)
    Move-Item $tmp $stateFile -Force
  } catch {
    Write-Log ("state: gagal simpan ({0})" -f $_.Exception.Message)
  }
}

# ---------------------------------------------------------------------------
# proses usque / rotator
# ---------------------------------------------------------------------------
function Get-UsqueMap {
  $map = @{}
  foreach ($p in @(Get-CimInstance Win32_Process -Filter "Name='usque.exe'" 2>$null)) {
    $cmd = [string]$p.CommandLine
    if ($cmd -notmatch '\bsocks\b') { continue }
    if ($cmd -match '-p\s+(\d+)') {
      $map[[int]$Matches[1]] = [pscustomobject]@{
        Pid     = [int]$p.ProcessId
        Created = $p.CreationDate
        Http2   = ($cmd -match '--http2')
        Cmd     = $cmd
      }
    }
  }
  return $map
}

function Get-ProcessAge([object]$proc) {
  if (-not $proc -or -not $proc.Created) { return 9999 }
  try { return ((Get-Date) - [DateTime]$proc.Created).TotalSeconds } catch { return 9999 }
}

function Stop-SlotProcess([int]$port) {
  $n = 0
  foreach ($p in @(Get-CimInstance Win32_Process -Filter "Name='usque.exe'" 2>$null)) {
    if ([string]$p.CommandLine -match ("-p\s+" + $port + "(\s|$)")) {
      Stop-Process -Id $p.ProcessId -Force
      $n++
    }
  }
  if ($n -gt 0) {
    for ($i = 0; $i -lt 10; $i++) { if (-not (Test-Port $port)) { break }; Start-Sleep -Milliseconds 200 }
  }
  return $n
}

function Start-Slot([int]$slot, [string]$why, [hashtable]$map) {
  $port = $BasePort + $slot - 1
  $conf = Join-Path $warpDir ("warp-{0}.json" -f $slot)
  if (-not (Test-Path $conf)) { Write-Log "  device ${slot}: warp-$slot.json tidak ada"; return $false }

  # Cloudflare memutar public key endpoint MASQUE. Config lama lalu gagal
  # dengan "remote endpoint has a different public key than what we trust in
  # config.json" dan device berputar-putar reconnect tanpa pernah keluar
  # (port tetap listen, jadi terlihat hidup). `usque enroll` mengambil ulang
  # endpoint_pub_key tanpa mengganti kunci device, jadi prefix keluar tetap.
  $errFile = Join-Path $logDir ("usque-{0}.err" -f $slot)
  if (Test-Path $errFile) {
    # Cek beberapa baris terakhir, bukan hanya baris terakhir: sesudah error
    # x509 biasanya ada baris "SOCKS client ... closed during negotiation",
    # jadi error "different public key" bisa bukan baris paling akhir.
    $tail = @()
    try { $tail = @(Get-Content $errFile -Tail 20 -ErrorAction SilentlyContinue | Where-Object { $_.Trim() }) } catch {}
    # Kosongkan sekarang supaya run berikutnya tidak mewarisi teks lama.
    try { [System.IO.File]::WriteAllText($errFile, '') } catch {}
    $keyErr = $false
    foreach ($ln in $tail) { if ($ln -match 'different public key') { $keyErr = $true; break } }
    if ($keyErr) {
      # Urutan percobaan: LANGSUNG dulu, baru lewat device lain. Enroll hanya
      # butuh HTTPS ke api.cloudflareclient.com, dan saat semua device kena
      # kunci basi tidak ada satu pun proxy yang bisa dipakai - itulah yang
      # membuat perbaikan lama gagal ("enroll ulang tidak selesai/gagal") dan
      # device berputar tanpa egress. Proxy tetap dicoba kalau jaringan kampus
      # memblokir jalur langsung.
      $targets = @('')
      if ($livePorts -and $livePorts.Count -gt 0) { $targets += ('socks5://127.0.0.1:' + $livePorts[0]) }
      foreach ($repairProxy in $targets) {
        $label = if ($repairProxy) { $repairProxy } else { 'langsung' }
        $oldHttps = $env:HTTPS_PROXY
        $oldHttp = $env:HTTP_PROXY
        if ($repairProxy) { $env:HTTPS_PROXY = $repairProxy; $env:HTTP_PROXY = $repairProxy }
        else { $env:HTTPS_PROXY = ''; $env:HTTP_PROXY = '' }
        $enrolled = $false
        try {
          $ep = Start-Process -FilePath $usque -ArgumentList @('enroll', '-c', $conf) -WorkingDirectory $tools -WindowStyle Hidden -PassThru `
            -RedirectStandardOutput (Join-Path $logDir ("enroll-{0}.out" -f $slot)) `
            -RedirectStandardError (Join-Path $logDir ("enroll-{0}.err" -f $slot))
          if ($ep.WaitForExit(15000) -and $ep.ExitCode -eq 0) {
            $enrolled = $true
            Write-Log ("device {0}: endpoint_pub_key basi -> enroll ulang OK ({1})" -f $slot, $label)
            # Beri waktu flush file config sebelum proses usque membaca ulang;
            # start tepat pada detik yang sama bisa memakai endpoint_pub_key lama.
            Start-Sleep -Milliseconds 700
          } else {
            if (-not $ep.HasExited) { try { $ep.Kill() } catch {} }
            Write-Log ("device {0}: enroll ulang gagal ({1}) - coba jalur lain" -f $slot, $label)
          }
        } catch {
          Write-Log ("device {0}: enroll ulang error ({1}): {2}" -f $slot, $label, $_.Exception.Message)
        }
        $env:HTTPS_PROXY = $oldHttps
        $env:HTTP_PROXY = $oldHttp
        if ($enrolled) { break }
      }
    }
  }


  if ($map -and $map.ContainsKey($port)) {
    $age = Get-ProcessAge $map[$port]
    if ($age -lt $StartGraceSec) {
      Write-Log ("device {0} (port {1}) masih start ({2:N1}s) - tunggu" -f $slot, $port, $age)
      return $false
    }
    Write-Log ("device {0} (port {1}) proses ada tapi port mati ({2:N0}s) -> restart ({3})" -f $slot, $port, $age, $why)
    Stop-SlotProcess $port | Out-Null
    Start-Sleep -Milliseconds 150
  } elseif ($slotLast.ContainsKey($slot) -and ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $slotLast[$slot]) -lt $StartGraceSec) {
    # Baru saja kita start; proses mungkin belum muncul di snapshot $map.
    # Baca ulang dulu: kalau prosesnya sudah ada, tunggu; kalau tidak ada
    # (mati tepat setelah start / dibunuh), start lagi sekarang.
    $fresh = Get-UsqueMap
    if ($fresh.ContainsKey($port)) {
      Write-Log ("device {0} (port {1}) baru distart {2}s lalu - tunggu" -f $slot, $port, ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $slotLast[$slot]))
      return $false
    }
  }

  # SNI eksplisit: default --http2 (cloudflareaccess.com) kini menyajikan kunci
  # server yang berbeda dari pin endpoint_pub_key -> x509 ditolak. SNI
  # consumer-masque memakai kunci yang di-pin.
  $a = @('socks', '-c', $conf, '-p', "$port", '-b', '127.0.0.1', '--always-reconnect', '--http2', '-s', 'consumer-masque.cloudflareclient.com')
  Start-Process -FilePath $usque -ArgumentList $a -WorkingDirectory $tools -WindowStyle Hidden `
    -RedirectStandardOutput (Join-Path $logDir ("usque-$slot.log")) `
    -RedirectStandardError (Join-Path $logDir ("usque-$slot.err")) | Out-Null
  $slotLast[$slot] = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
  Write-Log ("heal: device {0} (port {1}) -> start usque --http2 ({2})" -f $slot, $port, $why)
  return $true
}

function Start-Rotator([int[]]$ports, [switch]$Force) {
  if (-not $ports -or $ports.Count -eq 0) { return $false }
  if (-not $Force -and (Test-Port $RotatorPort)) { return $true }
  Get-CimInstance Win32_Process -Filter "Name='node.exe'" 2>$null |
    Where-Object { $_.CommandLine -match 'rotator\.js' } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
  Start-Sleep -Milliseconds 200
  $spec = ($ports | Sort-Object -Unique | ForEach-Object { "socks5://127.0.0.1:$_" }) -join ','
  Remove-Item $statusFile -Force
  Start-Process -FilePath 'node' `
    -ArgumentList @(
      $rotator, '--port', "$RotatorPort", '--control', "$ControlPort",
      '--upstreams', $spec, '--keepalive', "$KeepaliveSec", '--active-ms', '120000',
      '--log', (Join-Path $logDir 'rotator.log'), '--status', $statusFile
    ) `
    -WorkingDirectory $here -WindowStyle Hidden `
    -RedirectStandardOutput (Join-Path $logDir 'rotator.out') `
    -RedirectStandardError (Join-Path $logDir 'rotator.err') | Out-Null
  return (Wait-Port $RotatorPort 8000)
}

function Start-PoolOn {
  $out = Join-Path $logDir 'pool-on.last.out'
  $err = Join-Path $logDir 'pool-on.last.err'
  Remove-Item $out, $err -Force
  Start-Process -FilePath 'powershell.exe' -WindowStyle Hidden `
    -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $poolOn, '-Http2', '-NoRestart', '-Quick', '-Devices', "$Devices") `
    -RedirectStandardOutput $out -RedirectStandardError $err | Out-Null
}

function Test-RecycleRunning([int]$slot) {
  foreach ($p in @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" 2>$null)) {
    $c = [string]$p.CommandLine
    if ($c -match 'recycle\.ps1' -and $c -match ("-Slot\s+" + $slot + "(\s|$)")) { return $true }
  }
  return $false
}

function Start-Recycle([int]$slot, [string]$proxy, [string]$reason) {
  # Satu slot hanya boleh punya satu recycle berjalan. Tanpa ini jalur burn dan
  # jalur "device rusak" bisa men-recycle slot yang sama bersamaan: dua enroll
  # berebut warp-N.json, prefix baru saling menimpa, dan device sempat mati.
  if (Test-RecycleRunning $slot) {
    Write-Log ("slot {0}: recycle masih berjalan - permintaan '{1}' digabung" -f $slot, $reason)
    return $false
  }
  $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $exePath, '-Slot', "$slot", '-Quiet', '-StartDevice', '-KeepRunning')
  if ($reason) { $a += @('-Reason', $reason) }
  if ($proxy) { $a += @('-Proxy', $proxy) }
  Start-Process -FilePath 'powershell.exe' -ArgumentList $a -WindowStyle Hidden `
    -RedirectStandardOutput (Join-Path $logDir ("recycle-slot{0}.out" -f $slot)) `
    -RedirectStandardError (Join-Path $logDir ("recycle-slot{0}.err" -f $slot)) | Out-Null
  return $true
}

# Batas recycle per jam (semua slot). Tanpa ini, prefix terbakar yang terus
# terulang bisa memicu puluhan recycle/jam (terukur 35 recycle dalam 1 jam).
# Hitung dari waktu mulai; yang lebih tua dari 1 jam dibuang.
function Test-RecycleBudget([int64]$epoch) {
  # Kalau kapasitas pool tinggal <=1 upstream (mis. 3 device mati / burned),
  # jatah 4/jam justru mengunci pemulihan: slot yang bisa jadi cadangan malah
  # dibiarkan menunggu sampai satu jam. Dalam kondisi itu recycle pemulihan
  # dilewatkan tanpa jatah; pengaman lain tetap jalan (satu slot satu recycle,
  # burnGuard 180 s, BlacklistHoldMin 20 menit). Jatah kembali berlaku begitu
  # kapasitas pulih di atas 1.
  if ($healthyNow -le 1) {
    if (-not $script:budgetBypass) {
      $script:budgetBypass = $true
      Write-Log ("recycle: kapasitas {0}/{1} - jatah {2}/jam dilewati sampai pulih" -f $healthyNow, $Devices, $RecycleMaxPerHour)
    }
    return $true
  }
  $script:budgetBypass = $false
  $cut = $epoch - 3600
  $script:recycleTimes = @($script:recycleTimes | Where-Object { [int64]$_ -ge $cut })
  return ($script:recycleTimes.Count -lt $RecycleMaxPerHour)
}

function Note-Recycle([int64]$epoch) {
  $script:recycleTimes += [int64]$epoch
}

# ---------------------------------------------------------------------------
# probe egress tiap device (deteksi IPv4 / prefix sama / blacklist)
# ---------------------------------------------------------------------------
$probePending = @{}

function Start-Probe([int]$slot, [int]$port) {
  $out = Join-Path $logDir ("probe-{0}.txt" -f $slot)
  $err = Join-Path $logDir ("probe-{0}.err" -f $slot)
  Remove-Item $out, $err -Force
  try {
    Start-Process -FilePath 'curl.exe' -WindowStyle Hidden `
      -ArgumentList @('-sS', '-m', "$ProbeTimeoutSec", '-x', ("socks5h://127.0.0.1:" + $port), 'https://www.cloudflare.com/cdn-cgi/trace') `
      -RedirectStandardOutput $out -RedirectStandardError $err | Out-Null
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $lastProbe[$slot] = $now
    $probePending[$slot] = $now
  } catch {}
}

function Read-Probe([int]$slot) {
  if (-not $probePending.ContainsKey($slot)) { return $null }
  $started = [int64]$probePending[$slot]
  $out = Join-Path $logDir ("probe-{0}.txt" -f $slot)
  if (-not (Test-Path $out)) {
    if (([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $started) -gt ($ProbeTimeoutSec + 4)) {
      $probePending.Remove($slot)
      return [pscustomobject]@{ done = $true; ip = ''; warp = '' }
    }
    return $null
  }
  $age = ([DateTime]::UtcNow - (Get-Item $out).LastWriteTimeUtc).TotalSeconds
  if ($age -lt 0.1 -and ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $started) -lt 1) { return $null }
  $text = ''
  try { $text = [System.IO.File]::ReadAllText($out) } catch {}
  Remove-Item $out, ($out + '.err') -Force
  $probePending.Remove($slot)
  $ip = ''
  $warp = ''
  if ($text -match '(?m)^ip=(\S+)') { $ip = $Matches[1].Trim() }
  if ($text -match '(?m)^warp=(\S+)') { $warp = $Matches[1].Trim() }
  return [pscustomobject]@{ done = $true; ip = $ip; warp = $warp }
}

function Get-Prefix([string]$ip) {
  $ip = ("$ip").Trim()
  if (-not $ip) { return '' }
  if ($ip -notmatch ':') { return $ip }
  $addr = $null
  $ok = [System.Net.IPAddress]::TryParse(($ip -replace '%\S+$', ''), [ref]$addr)
  if (-not $ok) { return $ip }
  $b = $addr.GetAddressBytes()
  if ($b.Length -ne 16) { return $ip }
  $groups = @()
  for ($i = 0; $i -lt 8; $i += 2) { $groups += ('{0:x2}{1:x2}' -f $b[$i], $b[$i + 1]) }
  return (($groups[0..3] -join ':') + '::/64')
}

function Get-BurntSet {
  $set = @{}
  $doc = Read-Json $burntFile
  if ($doc -and $doc.prefixes) {
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    foreach ($p in $doc.prefixes.PSObject.Properties) {
      if ([int64]$p.Value -gt $now) { $set[$p.Name] = $true }
    }
  }
  return $set
}

function Get-SlotPrefixAge {
  # umur (menit) sejak slot terakhir di-recycle; slot tanpa catatan dianggap tua
  $doc = Read-Json $prefixFile
  $now = [DateTime]::UtcNow
  $age = @{}
  for ($s = 1; $s -le $Devices; $s++) {
    $age[$s] = 1e9
    if (-not $doc -or -not $doc.devices) { continue }
    $dev = $doc.devices."$s"
    if (-not $dev -or -not $dev.at) { continue }
    $t = [DateTime]::MinValue
    if ([DateTime]::TryParse([string]$dev.at, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal, [ref]$t)) {
      $age[$s] = ($now - $t).TotalMinutes
    }
  }
  return $age
}

# ---------------------------------------------------------------------------
# burn-recycle: antrean dari rotator /burn
# ---------------------------------------------------------------------------
# Read-Json/Write-NoBom/Start-Recycle/Start-Probe/Read-Probe/Get-Prefix di atas
# dipakai apa adanya - tidak ada jalur recycle atau probe baru.
function Get-SlotPrefixInfo([int]$slot) {
  $doc = Read-Json $prefixFile
  if (-not $doc -or -not $doc.devices) { return $null }
  $dev = $doc.devices."$slot"
  if (-not $dev -or -not $dev.prefix) { return $null }
  $at = [int64]0
  if ($dev.at) {
    $dto = [DateTimeOffset]::MinValue
    if ([DateTimeOffset]::TryParse([string]$dev.at, [ref]$dto)) { $at = $dto.ToUnixTimeSeconds() }
  }
  return [pscustomobject]@{ prefix = "$($dev.prefix)"; ip = "$($dev.ip)"; atEpoch = $at }
}

function Save-BurnQueueJob($job) {
  if (-not $job -or -not $job.id) { return }
  $doc = [ordered]@{
    id         = "$($job.id)"
    addr       = "$($job.addr)"
    at         = "$($job.at)"
    slot       = [int]$job.slot
    old_prefix = "$($job.oldPrefix)"
    old_ip     = "$($job.oldIp)"
    phase      = "$($job.phase)"
    attempts   = [int]$job.attempts
    recycle_at = [int64]$job.recycleAt
    retry_at   = [int64]$job.retryAt
    probe_at   = [int64]$job.probeAt
  }
  $file = Join-Path $burnQueueDir ("{0}.json" -f $job.id)
  $tmp = $file + '.tmp'
  try {
    Write-NoBom $tmp ($doc | ConvertTo-Json -Depth 4)
    Move-Item $tmp $file -Force
  } catch {
    Write-Log ("burn-recycle: gagal simpan job {0}: {1}" -f $job.id, $_.Exception.Message)
  }
}

function Remove-BurnQueueJob([string]$id) {
  try { Remove-Item (Join-Path $burnQueueDir ("{0}.json" -f $id)) -Force } catch {}
  try { Remove-Item (Join-Path $burnQueueDir ("{0}.json.tmp" -f $id)) -Force } catch {}
}

function Write-BurnDone($job, [bool]$ok, [string]$reason, [string]$newPrefix, [string]$newIp) {
  $doc = [ordered]@{
    id         = "$($job.id)"
    addr       = "$($job.addr)"
    slot       = [int]$job.slot
    old_prefix = "$($job.oldPrefix)"
    old_ip     = "$($job.oldIp)"
    new_prefix = "$newPrefix"
    new_ip     = "$newIp"
    ok         = [bool]$ok
    reason     = "$reason"
    at         = ([DateTime]::UtcNow.ToString('o'))
  }
  $file = Join-Path $burnDoneDir ("{0}.json" -f $job.id)
  $tmp = $file + '.tmp'
  try {
    Write-NoBom $tmp ($doc | ConvertTo-Json -Depth 4)
    Move-Item $tmp $file -Force
  } catch {
    Write-Log ("burn-recycle: gagal tulis hasil job {0}: {1}" -f $job.id, $_.Exception.Message)
  }
  Remove-BurnQueueJob $job.id
}

function Clear-BurnFiles {
  $cut = [DateTime]::UtcNow.AddMinutes(-$burnMaxFileAgeMin)
  foreach ($dir in @($burnQueueDir, $burnDoneDir)) {
    if (-not (Test-Path $dir)) { continue }
    @(Get-ChildItem $dir -File -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTimeUtc -lt $cut }) |
      ForEach-Object { try { Remove-Item $_.FullName -Force } catch {} }
  }
}

# Ambil job tertua (satu per putaran). Progres yang tersimpan di file dipakai
# lagi supaya job yang tertinggal saat restart tidak mengulang recycle.
function Get-NextBurnJob {
  if (-not (Test-Path $burnQueueDir)) { return $null }
  $files = @(Get-ChildItem $burnQueueDir -Filter '*.json' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTimeUtc)
  foreach ($f in $files) {
    $doc = Read-Json $f.FullName
    if (-not $doc -or -not $doc.addr) {
      try { Remove-Item $f.FullName -Force } catch {}
      continue
    }
    $addr = "$($doc.addr)"
    # Job sudah punya hasil (rotator belum sempat membersihkan queue): jangan
    # di-recycle ulang, cukup buang queue-nya.
    $idNow = $(if ($doc.id) { "$($doc.id)" } else { $f.BaseName })
    if (Test-Path (Join-Path $burnDoneDir ("{0}.json" -f $idNow))) {
      Remove-BurnQueueJob $idNow
      continue
    }
    $port = 0
    if ($addr -match ':(\d+)$') { $port = [int]$Matches[1] }
    $slot = $port - ($BasePort - 1)
    $job = [pscustomobject]@{
      id        = $idNow
      addr      = $addr
      at        = $(if ($doc.at) { "$($doc.at)" } else { ([DateTime]::UtcNow.ToString('o')) })
      slot      = $slot
      oldPrefix = ""
      oldIp     = ""
      phase     = $(if ($doc.phase) { "$($doc.phase)" } else { 'new' })
      attempts  = $(if ($doc.attempts) { [int]$doc.attempts } else { 0 })
      recycleAt = $(if ($doc.recycle_at) { [int64]$doc.recycle_at } else { [int64]0 })
      retryAt   = $(if ($doc.retry_at) { [int64]$doc.retry_at } else { [int64]0 })
      probeAt   = 0
      newPrefix = ""
      newIp     = ""
    }
    if ($slot -lt 1 -or $slot -gt $Devices) {
      Write-BurnDone $job $false ("addr tidak valid: " + $addr) '' ''
      Write-Log ("burn-recycle: {0} addr tidak valid (slot {1}) -> ok=false" -f $addr, $slot)
      continue
    }
    if ($doc.old_prefix) {
      $job.oldPrefix = "$($doc.old_prefix)"
      $job.oldIp = "$($doc.old_ip)"
    } else {
      # SEBELUM recycle: prefix terakhir yang kita ukur, fallback warp\prefixes.json
      $info = $null
      if ($prefixes.ContainsKey($slot) -and $prefixes[$slot].prefix) {
        $info = [pscustomobject]@{ prefix = "$($prefixes[$slot].prefix)"; ip = "$($prefixes[$slot].ip)" }
      } else {
        $info = Get-SlotPrefixInfo $slot
      }
      if ($info) { $job.oldPrefix = "$($info.prefix)"; $job.oldIp = "$($info.ip)" }
      Save-BurnQueueJob $job
    }
    if (@('new', 'recycle', 'probe', 'retry') -notcontains $job.phase) { $job.phase = 'new' }
    return $job
  }
  return $null
}

# Validasi prefix hasil recycle. '' berarti valid.
function Test-BurnPrefix($job, [string]$prefix, [string]$ip, [string]$warp) {
  if (-not $prefix) { return 'prefix-tidak-valid' }
  if ($ip -notmatch ':') { return 'ipv4-egress' }
  if ("$warp" -ne 'on') { return 'warp-off' }
  if ($prefix -eq $job.oldPrefix) { return 'prefix-sama' }
  $burnt = Get-BurntSet
  if ($burnt.ContainsKey($prefix)) { return 'prefix-blacklist' }
  foreach ($k in @($prefixes.Keys)) {
    if ($k -ne $job.slot -and $prefixes[$k].prefix -eq $prefix) { return "prefix-sama-slot$k" }
  }
  return ''
}

function Start-BurnRecycle($job, [int64]$epoch) {
  if (-not (Start-Recycle $job.slot "http://127.0.0.1:$RotatorPort" 'burn-free-limit')) {
    # Slot sedang di-recycle jalur lain (mis. device rusak). Jangan menandai
    # phase 'recycle': recycleAt yang baru akan langsung timeout karena recycle
    # yang benar-benar jalan belum selesai, dan job berputar tiap interval.
    $job.phase = 'retry'
    $job.retryAt = $epoch + $burnRetryDelaySec
    Save-BurnQueueJob $job
    Write-Log ("burn-recycle: slot {0} {1} menunggu recycle lain selesai -> cek lagi {2}s" -f `
        $job.slot, $job.addr, $burnRetryDelaySec)
    return $job
  }
  $slotLast[$job.slot] = $epoch
  $job.phase = 'recycle'
  $job.recycleAt = $epoch
  $job.probeAt = 0
  $job.attempts = [int]$job.attempts + 1
  Save-BurnQueueJob $job
  Write-Log ("burn-recycle: slot {0} {1} mulai recycle (percobaan {2}, old={3})" -f `
      $job.slot, $job.addr, $job.attempts, $(if ($job.oldPrefix) { $job.oldPrefix } else { '?' }))
  return $job
}

function Retry-BurnJob($job, [int64]$epoch, [string]$reason) {
  if ([int]$job.attempts -ge (1 + $burnRetryMax)) {
    Write-BurnDone $job $false $reason '' ''
    Write-Log ("burn-recycle: slot {0} {1} GAGAL ({2}) -> cooldown 600s dibiarkan" -f $job.slot, $job.addr, $reason)
    return $null
  }
  $job.phase = 'retry'
  $job.retryAt = $epoch + $burnRetryDelaySec
  $job.probeAt = 0
  Save-BurnQueueJob $job
  Write-Log ("burn-recycle: slot {0} {1} percobaan {2} gagal ({3}) -> retry {4}s lagi" -f `
      $job.slot, $job.addr, $job.attempts, $reason, $burnRetryDelaySec)
  return $job
}

function Step-BurnJob($job, [int64]$epoch) {
  $port = $BasePort + $job.slot - 1

  # Jangan recycle stream yang masih hidup. Setelah /burn tunnel korban sudah
  # ditutup rotator; kalau masih ada, tunda putaran ini.
  $st = Get-RotatorState
  if ($st -and $st.tunnels_by_upstream) {
    $prop = $st.tunnels_by_upstream.PSObject.Properties["127.0.0.1:$port"]
    if ($prop -and [int]$prop.Value -gt 0) { return $job }
  }

  if ($job.phase -eq 'retry') {
    if ($epoch -lt $job.retryAt) { return $job }
    Start-BurnRecycle $job $epoch
    return $job
  }

  if ($job.phase -eq 'recycle') {
    # recycle.ps1 bisa lambat (enroll lewat proxy device lain). Selama prosesnya
    # masih hidup, jangan hitung timeout: cukup tunggu, dengan batas total 15
    # menit supaya job yang benar-benar macet tetap berakhir.
    if (Test-RecycleRunning $job.slot) {
      $age = 0
      $dto = [DateTimeOffset]::MinValue
      if ([DateTimeOffset]::TryParse([string]$job.at, [ref]$dto)) { $age = $epoch - $dto.ToUnixTimeSeconds() }
      if ($age -lt 900) { return $job }
      return (Retry-BurnJob $job $epoch 'recycle-macet')
    }
    if (($epoch - $job.recycleAt) -gt $burnRecycleTimeoutSec) {
      return (Retry-BurnJob $job $epoch 'recycle-timeout')
    }
    # recycle.ps1 baru menulis prefixes.json setelah device hidup dan egress
    # terukur: itu penanda recycle untuk slot ini selesai (berhasil).
    $info = Get-SlotPrefixInfo $job.slot
    if ($info -and $info.prefix -and $info.atEpoch -ge ($job.recycleAt - 2)) {
      $job.phase = 'probe'
      $job.probeAt = 0
      Save-BurnQueueJob $job
    }
    return $job
  }

  if ($job.phase -eq 'probe') {
    if (-not (Test-Port $port)) {
      if (($epoch - $job.recycleAt) -gt $burnRecycleTimeoutSec) { return (Retry-BurnJob $job $epoch 'port-mati') }
      return $job
    }
    if ([int64]$job.probeAt -le 0) {
      Start-Probe $job.slot $port
      $job.probeAt = $epoch
      Save-BurnQueueJob $job
      return $job
    }
    $res = Read-Probe $job.slot
    if (-not $res) {
      if (($epoch - $job.probeAt) -gt ($ProbeTimeoutSec + 8)) { return (Retry-BurnJob $job $epoch 'probe-timeout') }
      return $job
    }
    if (-not $res.ip) { return (Retry-BurnJob $job $epoch 'no-egress') }
    $newPrefix = Get-Prefix $res.ip
    $reason = Test-BurnPrefix $job $newPrefix $res.ip $res.warp
    $prefixes[$job.slot] = [pscustomobject]@{ prefix = $newPrefix; ip = $res.ip; at = ([DateTime]::UtcNow.ToString('o')) }
    if ($reason) {
      Write-Log ("burn-recycle: slot {0} {1} probe {2} ditolak ({3})" -f $job.slot, $job.addr, $res.ip, $reason)
      return (Retry-BurnJob $job $epoch $reason)
    }
    Write-BurnDone $job $true '' $newPrefix $res.ip
    Write-Log ("burn-recycle: slot {0} {1} old={2} new={3} ip={4}" -f `
        $job.slot, $job.addr, $(if ($job.oldPrefix) { $job.oldPrefix } else { '?' }), $newPrefix, $res.ip)
    return $null
  }

  # 'new' (atau phase tak dikenal): recycle sekarang, atau langsung selesai
  # kalau slot ini baru saja direcycle dan prefix-nya sudah berbeda.
  $lastAt = [int64]0
  if ($slotLast.ContainsKey($job.slot)) { $lastAt = [int64]$slotLast[$job.slot] }
  if ($job.phase -ne 'new') { $job.phase = 'new' }
  if ([int]$job.attempts -eq 0 -and $lastAt -gt 0 -and ($epoch - $lastAt) -lt $burnGuardSec) {
    $info = Get-SlotPrefixInfo $job.slot
    if ($info -and $info.prefix -and $info.prefix -ne $job.oldPrefix) {
      $reason = Test-BurnPrefix $job $info.prefix $info.ip 'on'
      if (-not $reason) {
        $prefixes[$job.slot] = [pscustomobject]@{ prefix = $info.prefix; ip = $info.ip; at = ([DateTime]::UtcNow.ToString('o')) }
        Write-BurnDone $job $true '' $info.prefix $info.ip
        Write-Log ("burn-recycle: slot {0} {1} old={2} new={3} ip={4}" -f `
            $job.slot, $job.addr, $(if ($job.oldPrefix) { $job.oldPrefix } else { '?' }), $info.prefix, $info.ip)
        return $null
      }
    }
    return $job
  }
  Start-BurnRecycle $job $epoch
  return $job
}

# ---------------------------------------------------------------------------
# alarm: healthy=0 lebih lama dari AlertAfterSec
# ---------------------------------------------------------------------------
# Sebelum ini kegagalan hanya ditulis ke log; 12:53 penjaga sempat mati dan 3
# device diam 17 menit tanpa ada yang tahu. Alarm ini yang menutup celah itu:
# ALERT.txt (dibaca manusia), alerts.log, snapshot diagnosa, dan popup Windows
# maksimal sekali per 15 menit supaya tidak jadi spam.
function Raise-Alert([string]$detail, [int64]$epoch) {
  $stamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
  $msg = "pool kampus tanpa device sehat - $detail"
  try { [System.IO.File]::WriteAllText($alertFile, ($stamp + ' ' + $msg + "`r`n"), (New-Object System.Text.UTF8Encoding($false))) } catch {}
  try { [System.IO.File]::AppendAllText($alertLog, ($stamp + ' ' + $msg + "`r`n"), (New-Object System.Text.UTF8Encoding($false))) } catch {}
  Write-Log ('ALERT: ' + $msg)
  if ($NoAlert) { return }
  if (($epoch - $alertLastPopup) -lt 900) { return }
  $script:alertLastPopup = $epoch
  $title = 'NGALIR: pool kampus mati'
  $body = (($detail -replace "'", '') + '. Cek campus\\diagnosa.ps1')
  try {
    Start-Process -FilePath 'powershell.exe' -WindowStyle Hidden -ArgumentList @(
      '-NoProfile', '-Command',
      "(New-Object -ComObject Wscript.Shell).Popup('$body', 10, '$title', 48) | Out-Null"
    ) | Out-Null
  } catch {}
  try {
    $snap = Join-Path $logDir ('alert-snapshot-{0}.txt' -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
    Start-Process -FilePath 'powershell.exe' -WindowStyle Hidden -ArgumentList @(
      '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $here 'diagnosa.ps1')
    ) -RedirectStandardOutput $snap -RedirectStandardError ($snap + '.err') | Out-Null
  } catch {}
}

function Clear-Alert {
  if ($alertActive) { Write-Log 'ALERT: pool pulih - device sehat lagi' }
  elseif (Test-Path $alertFile) { Write-Log 'ALERT: sisa ALERT.txt lama dihapus (pool sehat)' }
  Remove-Item $alertFile -Force -ErrorAction SilentlyContinue
}

# Uji jalur alarm tanpa menunggu pool benar-benar mati: dipakai setelah install
# untuk memastikan popup, ALERT.txt, alerts.log, dan snapshot diagnosa bekerja.
if ($TestAlert) {
  Write-Log 'UJI ALARM: memicu Raise-Alert secara manual (bukan kondisi nyata)'
  Raise-Alert 'UJI ALARM (manual -TestAlert): popup, ALERT.txt, alerts.log, snapshot' ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())
  Write-Log ("UJI ALARM: file ditulis ke {0}" -f $alertFile)
  if (Test-Path $alertFile) { Get-Content $alertFile | ForEach-Object { Write-Log ('  ' + $_) } }
  if (Test-Path $alertLog) { Write-Log ("UJI ALARM: alerts.log ada ({0} baris)" -f @(Get-Content $alertLog).Count) }
  exit 0
}

# ---------------------------------------------------------------------------
# state loop
# ---------------------------------------------------------------------------
$burnJob = $null
$lastSwitchAt = 0
$downSince = $null
$recoverSince = $null
$lastHeartbeat = 0
$healthySince = 0
$wifiModeAt = 0
$wifiModeRunning = $false
$lastSaved = ''

Write-Log ("pool-watch mulai (interval={0}s devices={1} recycleAfter={2}min fallbackAfter={3}s probe={4}s)" -f $IntervalSec, $Devices, $RecycleAfterMin, $FallbackAfterSec, $ProbeEverySec)
Test-DuplicateWarpIds

while ($true) {
  $now = [DateTime]::UtcNow
  $epoch = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
  $eg = Get-Egress
  $pin = Get-PinProfile
  $desired = ($eg.mode -eq 'http-connect') -or ($pin -like 'campus*') -or $fallbackActive

  if (-not $desired) {
    # Profil home (masque/direct): pool bukan jalur trafik, jangan sentuh apa pun.
    $downSince = $null
    $recoverSince = $null
    # Sisa alarm dari sesi kampus tidak boleh menyesatkan saat profil home.
    if ($alertActive -or (Test-Path $alertFile)) { Clear-Alert }
    $alertActive = $false
    $alertSince = 0
    if ($fallbackActive) {
      $fallbackActive = $false
      Save-State
    }
    if ($Once) { Write-Log 'pool-watch: profil bukan kampus, tidak ada aksi'; break }
    Start-Sleep -Seconds $IntervalSec
    continue
  }

  if (($epoch - $wifiModeAt) -ge 30) {
    $wifiModeAt = $epoch
    $self = $PID
    $wifiModeRunning = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" 2>$null |
      Where-Object { $_.ProcessId -ne $self -and $_.CommandLine -match 'wifi-mode\.ps1' }).Count -gt 0
  }

  # --- 1. kondisi pool -----------------------------------------------------
  $usqueMap = Get-UsqueMap
  $rotatorUp = Test-Port $RotatorPort
  # Kapasitas nyata (upstream yang tidak cooldown) dipakai untuk dua hal:
  # alarm dan keputusan menjatah recycle. healthy bisa berkedip karena
  # burn-thaw, jadi jangan dipakai sendirian sebagai syarat alarm.
  $stPool = Get-RotatorState
  $healthyNow = if ($stPool) { [int]$stPool.healthy } else { 0 }
  $livePorts = @()
  $deadSlots = @()
  $startingSlots = @()
  for ($s = 1; $s -le $Devices; $s++) {
    $p = $BasePort + $s - 1
    if (Test-Port $p) {
      $livePorts += $p
      if ($tries.ContainsKey($s)) { $tries.Remove($s) }
    } else {
      $deadSlots += $s
      if ($usqueMap.ContainsKey($p) -and (Get-ProcessAge $usqueMap[$p]) -lt $StartGraceSec) { $startingSlots += $s }
    }
  }

  # --- 2. device mati: start ulang kunci lama dulu, recycle setelah 2x -----
  $startedAny = $false
  foreach ($s in $deadSlots) {
    $p = $BasePort + $s - 1
    if ($usqueMap.ContainsKey($p) -and (Get-ProcessAge $usqueMap[$p]) -lt $StartGraceSec) {
      # proses baru distart, port belum listen: jangan hitung sebagai percobaan gagal
      continue
    }
    $triesNow = 0
    if ($tries.ContainsKey($s)) { $triesNow = [int]$tries[$s] }
    if ($triesNow -lt 2) {
      $tries[$s] = $triesNow + 1
      if (Start-Slot $s "mati (percobaan $($triesNow + 1)/2)" $usqueMap) { $startedAny = $true }
    } else {
      # Dua kali start dengan kunci lama tetap gagal: daftarkan kunci baru ke
      # slot ini (inilah "recycle" - jumlah device tetap, alamat keluar baru).
      $tries[$s] = 0
      $slotLast[$s] = $epoch
      $proxy = ''
      if ($rotatorUp) { $proxy = "http://127.0.0.1:$RotatorPort" }
      elseif ($livePorts.Count -gt 0) { $proxy = "socks5h://127.0.0.1:$($livePorts[0])" }
      Start-Recycle $s $proxy 'dead-2x'
      Write-Log ("device {0} tetap mati 2x -> recycle kunci baru ke slot {0} (proxy={1})" -f $s, $(if ($proxy) { $proxy } else { 'otomatis' }))
      $tries[$s] = 0
    }
  }

  # Beri waktu device yang baru distart untuk listen sebelum rotator dihitung.
  if ($startedAny) {
    $deadline = [DateTime]::UtcNow.AddMilliseconds($StartWaitMs)
    while ([DateTime]::UtcNow -lt $deadline) {
      $missing = $false
      for ($s = 1; $s -le $Devices; $s++) {
        $p = $BasePort + $s - 1
        if ($livePorts -notcontains $p -and -not (Test-Port $p)) { $missing = $true; break }
      }
      if (-not $missing) { break }
      Start-Sleep -Milliseconds 200
    }
    $livePorts = @()
    for ($s = 1; $s -le $Devices; $s++) { $p = $BasePort + $s - 1; if (Test-Port $p) { $livePorts += $p } }
    # Map lama belum memuat proses yang baru distart: baca ulang supaya bagian
    # rotator mendaftarkan port yang masih handshake (kalau tidak, rotator
    # menunggu satu tick lagi dan pemulihan jadi >20 s).
    $usqueMap = Get-UsqueMap
    $rotatorUp = Test-Port $RotatorPort
  }

  # --- 3. rotator: baru dinyalakan setelah ada device hidup -----------------
  if (-not $rotatorUp) {
    # Port yang prosesnya masih hidup/starting tetap didaftarkan supaya rotator
    # tidak perlu direstart lagi setelah device selesai handshake.
    $upstreamPorts = @()
    for ($s = 1; $s -le $Devices; $s++) {
      $p = $BasePort + $s - 1
      if (($livePorts -contains $p) -or $usqueMap.ContainsKey($p)) { $upstreamPorts += $p }
    }
    if ($upstreamPorts.Count -eq 0) {
      $noPortTicks++
      if ($noPortTicks -ge 2 -and ($epoch - $rotatorAt) -ge $PoolCooldownSec) {
        $rotatorAt = $epoch
        Start-PoolOn
        Write-Log 'heal: tidak ada device hidup setelah 2 putaran -> pool-on.ps1 -Http2 -NoRestart -Quick (latar)'
      }
    } else {
      $noPortTicks = 0
      $ok = Start-Rotator $upstreamPorts
      $rotatorUp = Test-Port $RotatorPort
      Write-Log ("heal: rotator 8899 mati -> dinyalakan dengan {0} upstream: {1}" -f $upstreamPorts.Count, $(if ($ok) { 'ok' } else { 'GAGAL' }))
    }
  } else {
    $stNow = Get-RotatorState
    $liveCount = $livePorts.Count
    if ($stNow -and [int]$stNow.total -lt $Devices -and $liveCount -eq $Devices -and ($epoch - $rotatorAt) -ge 30) {
      # rotator sempat dinyalakan saat sebagian device belum hidup: daftar
      # upstream-nya kurang. Sekarang semua hidup, restart supaya lengkap 4.
      $rotatorAt = $epoch
      $ok = Start-Rotator $livePorts -Force
      Write-Log ("heal: rotator cuma {0} upstream padahal {1} device hidup -> restart rotator: {2}" -f $stNow.total, $liveCount, $(if ($ok) { 'ok' } else { 'GAGAL' }))
    }
  }

  $poolHealthy = $rotatorUp -and ($livePorts.Count -ge 1)
  if ($poolHealthy) {
    if (-not $healthySince) { $healthySince = $epoch }
  } else {
    $healthySince = 0
  }

  # --- 3b. alarm: tidak ada kapasitas sama sekali --------------------------
  # Tiga kondisi yang membuat OpenCode pasti gagal: rotator mati, tidak ada
  # device hidup, atau semua upstream sedang cooldown/burned. Dulu semuanya
  # hanya jadi baris log; sekarang jadi ALERT.txt + notifikasi + snapshot.
  $stAlert = $stPool
  $noCapacity = (-not $rotatorUp) -or ($livePorts.Count -eq 0) -or
    ($stAlert -and [int]$stAlert.healthy -le 0) -or (-not $stAlert)
  if ($noCapacity) {
    if (-not $alertSince) { $alertSince = $epoch }
    if (-not $alertActive -and ($epoch - $alertSince) -ge $AlertAfterSec) {
      $alertActive = $true
      Raise-Alert ("rotator={0}, device={1}/{2}, upstream tersedia={3}, selama {4:N0} s" -f `
          $(if ($rotatorUp) { 'up' } else { 'DOWN' }), $livePorts.Count, $Devices, `
          $(if ($stAlert) { $stAlert.healthy } else { '-' }), ($epoch - $alertSince)) $epoch
    }
  } else {
    $alertSince = 0
    if ($alertActive -or (Test-Path $alertFile)) { Clear-Alert }
    $alertActive = $false
  }

  # --- 4. probe egress device (IPv4 / prefix sama / blacklist) -------------
  if ($poolHealthy -and -not $fallbackActive) {
    $burnt = Get-BurntSet
    $stProbe = Get-RotatorState
    for ($s = 1; $s -le $Devices; $s++) {
      $p = $BasePort + $s - 1
      if ($livePorts -notcontains $p) { continue }
      if ($slotLast.ContainsKey($s) -and ($epoch - $slotLast[$s]) -lt 30) { continue }

      $res = Read-Probe $s
      if ($res) {
        if (-not $res.ip) {
          $badProbe[$s] = [int]$badProbe[$s] + 1
          Write-Log ("probe: device {0} (port {1}) tidak keluar ({2}/{3})" -f $s, $p, $badProbe[$s], $WedgeRestarts)
          if ($badProbe[$s] -ge $WedgeRestarts) {
            $badProbe[$s] = 0
            $triesNow = 0
            if ($tries.ContainsKey($s)) { $triesNow = [int]$tries[$s] }
            if ($triesNow -lt 2) {
              $tries[$s] = $triesNow + 1
              if (Start-Slot $s "port hidup tapi tidak keluar ($($WedgeRestarts)x)" $usqueMap) { Write-Log ("device {0}: tunnel buntu -> start ulang kunci lama" -f $s) }
            } else {
              $tries[$s] = 0
              $proxy = "http://127.0.0.1:$RotatorPort"
              if (Test-RecycleBudget $epoch) {
                if (Start-Recycle $s $proxy 'no-egress') { Note-Recycle $epoch }
                Write-Log ("device {0}: tetap tidak keluar -> recycle kunci baru (alasan: no-egress)" -f $s)
              } else {
                Write-Log ("device {0}: tetap tidak keluar, tapi batas {1}/jam tercapai - tunggu putaran berikut" -f $s, $RecycleMaxPerHour)
              }
            }
          }
        } else {
          $badProbe[$s] = 0
          $prefix = Get-Prefix $res.ip
          $reason = ''
          if ($res.ip -notmatch ':') {
            $reason = 'ipv4-egress'
          } else {
            foreach ($k in @($prefixes.Keys)) {
              if ($k -ne $s -and $prefixes[$k].prefix -eq $prefix) { $reason = "prefix-sama-slot$k"; break }
            }
            if (-not $reason -and $burnt.ContainsKey($prefix)) { $reason = 'prefix-blacklist' }
          }
          $prefixes[$s] = [pscustomobject]@{ prefix = $prefix; ip = $res.ip; at = ([DateTime]::UtcNow.ToString('o')) }
          if ($reason) {
            # Prefix burnt yang didapat tepat setelah recycle = roulette: coba
            # sekali, lalu pakai dulu BlacklistHoldMin menit daripada berputar.
            $holdUntil = 0
            if ($blacklistHold.ContainsKey($s)) { $holdUntil = [int64]$blacklistHold[$s] }
            if ($reason -eq 'prefix-blacklist' -and $epoch -lt $holdUntil) {
              Write-Log ("device {0}: prefix {1} burnt lagi, hold s/d {2} - dipakai dulu" -f `
                  $s, $prefix, ([DateTimeOffset]::FromUnixTimeSeconds($holdUntil).LocalDateTime.ToString('HH:mm')))
            } elseif (-not (Test-RecycleBudget $epoch)) {
              Write-Log ("device {0}: perlu recycle ({1}) tapi batas {2}/jam tercapai - lewati putaran ini" -f `
                  $s, $reason, $RecycleMaxPerHour)
            } else {
              $slotLast[$s] = $epoch
              $tries[$s] = 0
              $proxy = "http://127.0.0.1:$RotatorPort"
              if (Start-Recycle $s $proxy $reason) { Note-Recycle $epoch }
              if ($reason -eq 'prefix-blacklist') { $blacklistHold[$s] = $epoch + ($BlacklistHoldMin * 60) }
              Write-Log ("device {0} rusak: keluar {1} ({2}) -> recycle slot {0}" -f $s, $res.ip, $reason)
            }
          }
        }
      } elseif (-not $probePending.ContainsKey($s)) {
        $last = 0
        if ($lastProbe.ContainsKey($s)) { $last = [int64]$lastProbe[$s] }
        if (($epoch - $last) -ge $ProbeEverySec) { Start-Probe $s $p }
      }
    }
  }

  # --- 5. fallback / pulih -------------------------------------------------
  if (-not $poolHealthy) {
    if (-not $downSince) { $downSince = $now; Write-Log 'pool mati: mulai hitung jendela fallback' }
    $recoverSince = $null
  } else {
    if ($downSince) { Write-Log ("pool hidup lagi setelah {0:N0} s" -f ($now - $downSince).TotalSeconds) }
    $downSince = $null
  }

  if (-not $NoFallback -and -not $wifiModeRunning -and -not $fallbackActive -and $downSince -and (($now - $downSince).TotalSeconds -ge $FallbackAfterSec) -and ($epoch - $lastSwitchAt) -ge 60) {
    $lastSwitchAt = $epoch
    if (Use-Profile 'campus-fallback') {
      $null = Restart-Daemon
      $fallbackActive = $true
      Save-State
      Write-Log 'fallback: pool tidak pulih -> config campus-fallback (direct), daemon restart, 0 kemungkinan 502'
      $downSince = $null
    }
  } elseif ($fallbackActive -and $poolHealthy -and -not $wifiModeRunning) {
    if (-not $recoverSince) { $recoverSince = $now }
    if ((($now - $recoverSince).TotalSeconds -ge $RecoverAfterSec) -and ($epoch - $lastSwitchAt) -ge 60) {
      $lastSwitchAt = $epoch
      if (Use-Profile 'campus') {
        $null = Restart-Daemon
        $fallbackActive = $false
        $recoverSince = $null
        Save-State
        Write-Log ("pulih: pool sehat {0}/{1} -> config campus (rotator 8899) dipakai lagi" -f $livePorts.Count, $Devices)
      }
    }
  }

  # --- 5b. burn-recycle (antrean rotator /burn) ----------------------------
  # Satu job per addr, maksimal satu job diproses per putaran supaya slot lain
  # tidak terganggu. Hasil ditulis ke burn-done; rotator yang membersihkan
  # cooldown setelah prefix benar-benar berganti.
  Clear-BurnFiles
  if (-not $burnJob) { $burnJob = Get-NextBurnJob }
  if ($burnJob) {
    $burnJob = Step-BurnJob $burnJob $epoch
  }
  Save-State

  # --- 6. recycle otomatis slot yang menganggur ----------------------------
  $recycleStable = $poolHealthy -and $healthySince -gt 0 -and ($epoch - $healthySince) -ge 120 -and $livePorts.Count -eq $Devices
  if (-not $NoRecycle -and $RecycleAfterMin -gt 0 -and $recycleStable -and -not $fallbackActive) {
    $age = Get-SlotPrefixAge
    $st = Get-RotatorState
    $candidate = 0
    $candidateAge = 0
    for ($s = 1; $s -le $Devices; $s++) {
      if ($tries.ContainsKey($s) -and [int]$tries[$s] -gt 0) { continue }
      # Baru saja di-recycle: prefixes.json belum sempat ter-update, jangan
      # sampai memilih slot yang sama berulang tiap tick (recycle ganda).
      if ($slotLast.ContainsKey($s) -and ($epoch - $slotLast[$s]) -lt 180) { continue }
      $p = $BasePort + $s - 1
      if ($livePorts -notcontains $p) { continue }
      $inflight = 0
      if ($st -and $st.tunnels_by_upstream) {
        $key = "127.0.0.1:$p"
        $prop = $st.tunnels_by_upstream.PSObject.Properties[$key]
        if ($prop) { $inflight = [int]$prop.Value }
      }
      if ($inflight -gt 0) { continue }
      if ($age[$s] -ge $RecycleAfterMin -and $age[$s] -gt $candidateAge) { $candidate = $s; $candidateAge = $age[$s] }
    }
    if ($candidate -gt 0) {
      # Cek ulang tepat sebelum recycle: jangan pernah menutup tunnel yang baru saja aktif.
      $st2 = Get-RotatorState
      $key = "127.0.0.1:$($BasePort + $candidate - 1)"
      $inflight2 = 0
      if ($st2 -and $st2.tunnels_by_upstream) {
        $prop = $st2.tunnels_by_upstream.PSObject.Properties[$key]
        if ($prop) { $inflight2 = [int]$prop.Value }
      }
      if ($inflight2 -eq 0) {
        if (-not (Test-RecycleBudget $epoch)) {
          Write-Log ("recycle otomatis: slot {0} sudah {1:N0} menit, tapi batas {2}/jam tercapai - tunggu" -f `
              $candidate, $candidateAge, $RecycleMaxPerHour)
        } else {
          $slotLast[$candidate] = $epoch
          if (Start-Recycle $candidate "http://127.0.0.1:$RotatorPort" ("idle-{0}min" -f [int]$candidateAge)) { Note-Recycle $epoch }
          $howLong = if ($candidateAge -ge 100000) { 'belum pernah di-recycle' } else { ('menganggur {0:N0} menit' -f $candidateAge) }
          Write-Log ("recycle otomatis: slot {0} {1} -> kunci baru + IP baru masuk slot {0}" -f $candidate, $howLong)
        }
      }
    }
  }

  # --- 7. heartbeat + simpan state ----------------------------------------
  if (($epoch - $lastHeartbeat) -ge 60) {
    $lastHeartbeat = $epoch
    $st = Get-RotatorState
    $pfx = @()
    for ($s = 1; $s -le $Devices; $s++) { if ($prefixes.ContainsKey($s) -and $prefixes[$s].prefix) { $pfx += ("{0}={1}" -f $s, $prefixes[$s].prefix) } }
    Write-Log ("status: mode={0} rotator={1} device={2}/{3} tunnels={4} healthy={5} fallback={6} pin={7} prefix=[{8}]" -f `
        $eg.mode, $(if ($rotatorUp) { 'up' } else { 'DOWN' }), $livePorts.Count, $Devices, `
        $(if ($st) { $st.tunnels } else { '-' }), $(if ($st) { $st.healthy } else { '-' }), $fallbackActive, $(if ($pin) { $pin } else { '-' }), ($pfx -join ','))
  }
  Save-State

  if ($Once) { break }
  Start-Sleep -Seconds $IntervalSec
}

try { $mutex.ReleaseMutex() } catch {}

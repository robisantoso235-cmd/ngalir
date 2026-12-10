#requires -Version 5.1
<#
  pool-on.ps1 - rotasi IP gratis lewat banyak device WARP + usque SOCKS5.

  Kenapa SOCKS5, bukan http-proxy:
    usque mode `http-proxy` / `l4-http-proxy` / `l4-socks` memilih IPv4 untuk
    tujuan dual-stack. Egress IPv4 WARP gratis dipakai bersama semua device
    (104.28.x.x), jadi rotasinya tidak mengganti IP (sudah diukur: l4-socks
    memberi ip=104.28.219.241 di semua device). Mode `socks` (stack penuh)
    memilih IPv6, dan IPv6 WARP berbeda per device (2a09:...). Jadi rotasi
    yang benar hanya lewat `usque socks`.

  Kalau UDP 443 diblokir kampus (tunnel mati setelah handshake):
    `usque socks --http2` memakai HTTP/2 di atas TCP+TLS 443, bukan QUIC/UDP.
    Sudah diukur di UNDIPConnect 9 Des 13:53: warp=on, IPv6 2a09:...
    Jadi HTTP/2 adalah DEFAULT sekarang; pakai -Quic kalau ingin QUIC/UDP.

  Yang dilakukan:
    1. cek TCP 443 ke endpoint WARP 162.159.198.2
    2. backup config.json -> campus\backup-pool-<stamp>\
    3. daftar device WARP baru bila belum ada  -> campus\warp\warp-N.json
    4. jalankan N instance `usque socks` (port 1100N)
    5. jalankan rotator.js (round-robin HTTP CONNECT -> SOCKS5) di 8899
    6. ukur exit IP langsung ke rotator (harus IPv6 dan berbeda)
    7. tulis config UnlimitedCode: egress http-connect -> rotator
    8. restart daemon + uji models.opencode.ai dan exit IP lewat UC

  Matikan: pool-off.ps1

  Contoh:
    powershell -ExecutionPolicy Bypass -File pool-on.ps1
    powershell -ExecutionPolicy Bypass -File pool-on.ps1 -Devices 5
    powershell -ExecutionPolicy Bypass -File pool-on.ps1 -Quic
    powershell -ExecutionPolicy Bypass -File pool-on.ps1 -NoRestart
    powershell -ExecutionPolicy Bypass -File pool-on.ps1 -Http2 -NoRestart -Quick

  -Quick: lewati verifikasi exit IP / proxy (dipakai UI saat switch profil,
          supaya tombol tidak menunggu puluhan detik).
#>
[CmdletBinding()]
param(
  [int]$Devices = 4,
  [int]$BasePort = 11001,
  [int]$RotatorPort = 8899,
  [int]$ControlPort = 8898,
  # Keepalive = cek tiap upstream dengan CONNECT sungguhan ke cloudflare.com.
  # 15 detik berarti 23.040 tunnel/hari untuk 4 device (15x trafik user), jadi
  # default 60 detik: cukup untuk deteksi mati, seperempat beban WARP.
  [int]$KeepaliveSec = 60,
  [switch]$Http2,
  [switch]$Quic,
  [switch]$NoRestart,
  [switch]$Quick
)

$ErrorActionPreference = 'SilentlyContinue'
$localApp = $env:LOCALAPPDATA
if (-not $localApp) { $localApp = [Environment]::GetFolderPath('LocalApplicationData') }
$ucHome = Join-Path $localApp 'UnlimitedCode'
$exe = Join-Path $ucHome 'unlimitedcode.exe'
$cfgPath = Join-Path $ucHome 'config.json'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$tools = Join-Path $here 'tools'
$usque = Join-Path $tools 'usque.exe'
$warpDir = Join-Path $here 'warp'
$logDir = Join-Path $here 'logs'
$rotator = Join-Path $here 'rotator.js'
$statusFile = Join-Path $here 'pool-status.json'
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$warpEndpoint = '162.159.198.2'

Write-Host 'UnlimitedCode - pool rotasi (usque SOCKS5 + rotator)' -ForegroundColor Green
if ($Quic) { $Http2 = $false } elseif (-not $Http2) { $Http2 = $true }
if ($Http2) { Write-Host '  mode transport: HTTP/2 di atas TCP 443 (default; kampus memblokir data QUIC/UDP)' -ForegroundColor Cyan }
else { Write-Host '  mode transport: QUIC/UDP 443 (-Quic)' -ForegroundColor Cyan }

if (-not (Test-Path $exe)) { Write-Host "Tidak ada unlimitedcode.exe di $ucHome" -ForegroundColor Red; exit 1 }
if (-not (Test-Path $usque)) { Write-Host "Tidak ada usque.exe di $tools" -ForegroundColor Red; exit 1 }
if (-not (Test-Path $rotator)) { Write-Host "Tidak ada rotator.js di $here" -ForegroundColor Red; exit 1 }
if ($Devices -lt 1) { Write-Host '-Devices minimal 1' -ForegroundColor Red; exit 1 }
if (-not (Get-Command node -ErrorAction SilentlyContinue)) { Write-Host 'node tidak ada di PATH' -ForegroundColor Red; exit 1 }

New-Item -ItemType Directory -Force -Path $warpDir, $logDir | Out-Null

function Write-Step([string]$t) { Write-Host "  - $t" }
function Read-Json([string]$path) {
  $raw = [System.IO.File]::ReadAllText($path) -replace "^\uFEFF", ""
  return ($raw | ConvertFrom-Json)
}
function Write-NoBom([string]$path, [string]$text) {
  [System.IO.File]::WriteAllText($path, $text, (New-Object System.Text.UTF8Encoding($false)))
}
function Get-DaemonHealth {
  try { (Invoke-RestMethod -Uri 'http://127.0.0.1:42988/health' -TimeoutSec 1).ok } catch { $false }
}
function Test-Port([int]$port) {
  $c = New-Object System.Net.Sockets.TcpClient
  try { $c.Connect('127.0.0.1', $port); $c.Close(); return $true } catch { return $false }
}
function Test-Tcp([string]$target, [int]$port) {
  $c = New-Object System.Net.Sockets.TcpClient
  try {
    $t = $c.ConnectAsync($target, $port)
    if (-not $t.Wait(5000)) { return $false }
    $c.Close(); return $true
  } catch { return $false } finally { $c.Dispose() }
}
function Stop-OldPool {
  $killed = 0
  foreach ($p in @(Get-CimInstance Win32_Process -Filter "Name='usque.exe'" | Where-Object { $_.CommandLine -match 'socks' })) {
    Stop-Process -Id $p.ProcessId -Force; $killed++
  }
  foreach ($p in @(Get-CimInstance Win32_Process -Filter "Name='node.exe'" | Where-Object { $_.CommandLine -match 'rotator\.js' })) {
    Stop-Process -Id $p.ProcessId -Force; $killed++
  }
  if ($killed -gt 0) { Write-Step "pool lama dihentikan ($killed proses)" }
}
# Daftar device dengan batas waktu: `usque register` bisa menggantung kalau
# api.cloudflareclient.com tidak terjangkau (DNS kampus memblokir), dan dulu itu
# membuat seluruh pool ikut macet.
function Invoke-UsqueRegister([string]$conf, [int]$timeoutSec = 30) {
  $leaf = Split-Path -Leaf $conf
  $outFile = Join-Path $logDir ("register-{0}.out" -f $leaf)
  $errFile = Join-Path $logDir ("register-{0}.err" -f $leaf)
  Remove-Item $outFile, $errFile -Force
  $text = @()
  try {
    $p = Start-Process -FilePath $usque -ArgumentList @('register', '--accept-tos', '-c', $conf) `
      -WorkingDirectory $tools -WindowStyle Hidden -PassThru `
      -RedirectStandardOutput $outFile -RedirectStandardError $errFile
    if (-not $p.WaitForExit($timeoutSec * 1000)) {
      try { $p.Kill() } catch { }
      $text += ("timeout {0}s (api.cloudflareclient.com tidak terjangkau?)" -f $timeoutSec)
    }
  } catch {
    $text += $_.Exception.Message
  }
  foreach ($f in @($outFile, $errFile)) {
    if (Test-Path $f) {
      $tail = @(Get-Content $f -Tail 3 | Where-Object { $_ })
      if ($tail.Count -gt 0) { $text += ($tail -join ' ') }
    }
  }
  if ($text.Count -eq 0) { $text += 'tidak ada output' }
  return $text
}
function Start-UsqueDevice($dev) {
  $a = @('socks', '-c', $dev.Conf, '-p', "$($dev.Port)", '-b', '127.0.0.1', '--always-reconnect')
  if ($Http2) {
    # --http2 default-nya memakai SNI cloudflareaccess.com. Edge Cloudflare
    # sekarang menyajikan sertifikat/kunci lain untuk SNI itu, jadi pin di
    # endpoint_pub_key ditolak (x509: different public key). SNI consumer-masque
    # masih memakai kunci yang di-pin dan tunnel tersambung normal.
    $a += '--http2'
    $a += @('-s', 'consumer-masque.cloudflareclient.com')
  }
  $log = Join-Path $logDir ("usque-{0}.log" -f $dev.Index)
  $err = Join-Path $logDir ("usque-{0}.err" -f $dev.Index)
  Remove-Item $log, $err -Force
  Start-Process -FilePath $usque -ArgumentList $a -WorkingDirectory $tools -WindowStyle Hidden `
    -RedirectStandardOutput $log -RedirectStandardError $err | Out-Null
}
function Stop-UsqueDevice([int]$port) {
  Get-CimInstance Win32_Process -Filter "Name='usque.exe'" |
    Where-Object { $_.CommandLine -match ("-p\s+" + $port + "(\s|$)") } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
}
function Get-UsqueReason([int]$index) {
  $parts = @()
  foreach ($name in @("usque-$index.err", "usque-$index.log")) {
    $p = Join-Path $logDir $name
    if (Test-Path $p) {
      $tail = @(Get-Content $p -Tail 3 | Where-Object { $_ })
      if ($tail.Count -gt 0) { $parts += ("{0}: {1}" -f $name, ($tail -join ' | ')) }
    }
  }
  if ($parts.Count -eq 0) { $parts += ("tidak ada output di usque-$index.log / usque-$index.err") }
  return ($parts -join ' ;; ')
}
function Get-Trace([string]$proxy) {
  $r = & curl.exe -s -m 40 -x $proxy 'https://www.cloudflare.com/cdn-cgi/trace' 2>$null
  if (-not $r) { return $null }
  $ip = ($r | Select-String '^ip=' | Select-Object -First 1) -replace '^ip=|\r|\n', ''
  $warp = ($r | Select-String '^warp=' | Select-Object -First 1) -replace '^warp=|\r|\n', ''
  return [pscustomobject]@{ ip = $ip; warp = $warp }
}
function Get-V6([string]$proxy) {
  $r = & curl.exe -s -m 40 -x $proxy 'https://ipv6.icanhazip.com' 2>$null
  if (-not $r) { return '' }
  return ($r | Select-Object -First 1).ToString().Trim()
}

# 1. TCP 443 ke endpoint WARP (jalan kalau UDP diblokir)
$tcpOk = Test-Tcp $warpEndpoint 443
Write-Step ("TCP 443 -> {0}:443 : {1}" -f $warpEndpoint, $(if ($tcpOk) { 'OK (tunnel bisa lewat TCP)' } else { 'GAGAL (TCP 443 juga diblokir)' }))
if (-not $tcpOk -and $Http2) { Write-Host '  -Http2 butuh TCP 443; tes gagal, kemungkinan tetap gagal di jaringan ini.' -ForegroundColor Yellow }

# 2. backup + baseline
# Baseline = profil "home" repo (config.example.json). Dengan begitu pool-off /
# SSID pindah ke wifi biasa selalu mengembalikan default repo, bukan config pool
# yang rotator-nya sudah mati.
$baseline = Join-Path $here 'config.baseline.json'
$homeProfile = Join-Path $here 'profiles\home.json'
if (Test-Path $homeProfile) {
  $homeText = [System.IO.File]::ReadAllText($homeProfile) -replace '^\uFEFF', ''
  [System.IO.File]::WriteAllText($baseline, $homeText, (New-Object System.Text.UTF8Encoding($false)))
}

$bk = Join-Path $here "backup-pool-$stamp"
New-Item -ItemType Directory -Force -Path $bk | Out-Null
if (Test-Path $baseline) { Copy-Item $baseline (Join-Path $bk 'config.json') -Force }
elseif (Test-Path $cfgPath) { Copy-Item $cfgPath (Join-Path $bk 'config.json') -Force }
Write-Step "backup config -> campus\backup-pool-$stamp\config.json"
if (Test-Path $baseline) { Write-Step 'baseline (config pra-pool) -> campus\config.baseline.json' }
else { Write-Step 'PERINGATAN: baseline belum ada; pool-off akan memakai config backup terakhir' }

# 3. device WARP (device yang gagal disiapkan dilewati, bukan menggagalkan pool)
# NB: nama variabel tidak boleh `$devices - PowerShell tidak case-sensitive, jadi
# itu menimpa parameter -Devices.
$devList = @()
for ($i = 1; $i -le $Devices; $i++) {
  $port = $BasePort + $i - 1
  $conf = Join-Path $warpDir "warp-$i.json"
  if (-not (Test-Path $conf)) {
    Write-Step "daftar device baru warp-$i.json (butuh internet non-kampus)"
    $out = Invoke-UsqueRegister $conf
    if (-not (Test-Path $conf)) {
      Write-Host ("  GAGAL daftar device {0}: {1}" -f $i, ($out -join ' ')) -ForegroundColor Red
      Write-Host ("  api.cloudflareclient.com diblokir di kampus; device {0} (port {1}) dilewati, pool lanjut dengan device lain." -f $i, $port) -ForegroundColor Yellow
      continue
    }
  }
  $devList += [pscustomobject]@{ Index = $i; Port = $port; Conf = $conf }
}
if ($devList.Count -eq 0) {
  Write-Host '  tidak ada device WARP yang siap - daftar device dari hotspot/rumah lalu ulangi' -ForegroundColor Red
  exit 1
}
$ports = @($devList | ForEach-Object { $_.Port })
Write-Step ("{0} device siap (port {1}..{2})" -f $devList.Count, $ports[0], $ports[-1])

# 4. usque socks - start per device, deteksi gagal, retry bounded (max 2)
# Dulu semuanya distart sekaligus lalu hanya dihitung port yang listen, jadi device
# yang gagal tidak terlihat alasannya dan pool tetap dianggap siap.
Stop-OldPool
# Start SEMUA device sekaligus, lalu tunggu port-nya bersamaan. Versi lama
# menunggu 10 s per device secara berurutan: 4 device bisa 40 s lebih, dan
# kalau satu device lambat seluruh pool ikut tertahan. Sekarang round 1
# paralel ~12 s, round 2 hanya untuk device yang benar-benar gagal.
$active = @()
$remaining = @($devList)
for ($round = 0; $round -le 1 -and $remaining.Count -gt 0; $round++) {
  if ($round -gt 0) {
    Write-Step ("{0} device belum listen -> start ulang (retry 1/1)" -f $remaining.Count)
    Start-Sleep -Milliseconds 300
  }
  foreach ($dev in $remaining) {
    if ($round -gt 0) { Stop-UsqueDevice $dev.Port }
    Start-UsqueDevice $dev
  }
  $deadline = [DateTime]::UtcNow.AddSeconds(12)
  while ([DateTime]::UtcNow -lt $deadline) {
    $notYet = @($remaining | Where-Object { -not (Test-Port $_.Port) })
    if ($notYet.Count -eq 0) { break }
    Start-Sleep -Milliseconds 250
  }
  $still = @()
  foreach ($dev in $remaining) {
    if (Test-Port $dev.Port) {
      $active += $dev
      Write-Step ("device {0} port {1}: listen" -f $dev.Index, $dev.Port)
    } else {
      $still += $dev
    }
  }
  $remaining = @($still)
}
foreach ($dev in $remaining) {
  Write-Step ("device {0} port {1}: TIDAK listen - {2}" -f $dev.Index, $dev.Port, (Get-UsqueReason $dev.Index))
  Write-Host ("  device {0} port {1}: tetap gagal setelah 2 putaran -> dikeluarkan dari upstream rotator" -f $dev.Index, $dev.Port) -ForegroundColor Yellow
  Stop-UsqueDevice $dev.Port
}
if ($active.Count -eq 0) {
  Write-Host '  tidak ada port usque yang listen - cek campus\logs\usque-*.err' -ForegroundColor Red
  exit 1
}
Write-Step ("usque socks: {0}/{1} port listen" -f $active.Count, $devList.Count)

# 4b. uji tiap device: harus keluar IPv6. Yang mati dicoba daftar ulang, lalu diuji lagi.
function Test-DeviceV6([int]$port) {
  $r = & curl.exe -s -m 25 -x "socks5h://127.0.0.1:$port" https://ipv6.icanhazip.com 2>$null
  $t = ("$r").Trim()
  if ($t -match ':') { return $t }
  return ""
}
$live = @()
$dead = @()
foreach ($dev in $active) {
  $ip = Test-DeviceV6 $dev.Port
  if ($ip) { $live += $dev; Write-Step ("device {0} port {1}: {2}" -f $dev.Index, $dev.Port, $ip) }
  else { $dead += $dev; Write-Step ("device {0} port {1}: TIDAK keluar IPv6 (tunnel mati)" -f $dev.Index, $dev.Port) }
}
foreach ($dev in $dead) {
  $bad = Join-Path $warpDir ("warp-{0}.bad-{1}.json" -f $dev.Index, $stamp)
  Stop-UsqueDevice $dev.Port
  if (Test-Path $dev.Conf) { Move-Item $dev.Conf $bad -Force }
  $out = Invoke-UsqueRegister $dev.Conf
  if (-not (Test-Path $dev.Conf)) {
    # Kredensial lama jangan hilang: kalau daftar ulang gagal (mis. diblokir kampus),
    # pulihkan supaya device masih bisa dipakai saat jaringan normal.
    if (Test-Path $bad) { Move-Item $bad $dev.Conf -Force }
    Write-Step ("device {0}: daftar ulang GAGAL ({1}); kredensial lama dipulihkan, device dilewati" -f $dev.Index, ($out | Select-Object -Last 1))
    continue
  }
  Start-UsqueDevice $dev
  Start-Sleep -Seconds 2
  $ip = Test-DeviceV6 $dev.Port
  if ($ip) { $live += $dev; Write-Step ("device {0}: pulih -> {1}" -f $dev.Index, $ip) }
  else { Write-Step ("device {0}: tetap mati, dilewati rotator" -f $dev.Index) }
}
$devPorts = @($live | ForEach-Object { $_.Port } | Sort-Object -Unique)
if ($devPorts.Count -eq 0) {
  Write-Host '  tidak ada device yang keluar IPv6 - cek logs\usque-*.err' -ForegroundColor Red
  exit 1
}
Write-Step ("device hidup: {0}/{1}" -f $devPorts.Count, $Devices)

# 5. rotator
$spec = ($devPorts | ForEach-Object { "socks5://127.0.0.1:$_" }) -join ','
Remove-Item $statusFile -Force
Start-Process -FilePath 'node' `
  -ArgumentList @($rotator, '--port', "$RotatorPort", '--control', "$ControlPort", '--upstreams', $spec, '--keepalive', "$KeepaliveSec", '--log', (Join-Path $logDir 'rotator.log'), '--status', $statusFile) `
  -WorkingDirectory $here -WindowStyle Hidden `
  -RedirectStandardOutput (Join-Path $logDir 'rotator.out') `
  -RedirectStandardError (Join-Path $logDir 'rotator.err') | Out-Null
$rok = $false
for ($t = 0; $t -lt 40; $t++) { if (Test-Port $RotatorPort) { $rok = $true; break }; Start-Sleep -Milliseconds 250 }
if (-not $rok) {
  Write-Host '  rotator gagal listen - cek campus\logs\rotator.err' -ForegroundColor Red
  Get-Content (Join-Path $logDir 'rotator.err') -Tail 5 | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray }
  exit 1
}
Write-Step "rotator: 127.0.0.1:$RotatorPort -> $($devPorts.Count) upstream SOCKS5 (control $ControlPort)"
Start-Sleep -Milliseconds 800

if (-not $Quick) {
# 6. bukti langsung: exit IP per upstream harus IPv6 dan berbeda
Write-Host ''
Write-Host '  exit IP langsung lewat rotator (ipv6.icanhazip.com):' -ForegroundColor Cyan
$direct = @()
for ($n = 1; $n -le [Math]::Max(3, $Devices); $n++) {
  $ip = Get-V6 "http://127.0.0.1:$RotatorPort"
  if ($ip) { $direct += $ip; Write-Step ("request {0}: {1}" -f $n, $ip) }
  else { Write-Step "request $n : kosong (upstream error / bukan IPv6)" }
}
$dUniq = @($direct | Sort-Object -Unique)
$v6Count = @($direct | Where-Object { $_ -match ':' }).Count
if ($dUniq.Count -ge 2) {
  Write-Host ("  rotator: {0} IP unik dari {1} request ({2} IPv6)." -f $dUniq.Count, $direct.Count, $v6Count) -ForegroundColor Green
} elseif ($direct.Count -gt 0) {
  Write-Host '  rotator: IP tidak berubah - cek campus\logs\rotator.log.' -ForegroundColor Yellow
} else {
  Write-Host '  rotator: tidak ada balasan - cek logs\usque-*.err.' -ForegroundColor Yellow
}

}

# 7. config UnlimitedCode = campus\profiles\campus.json (satu sumber kebenaran)
$campusProfile = Join-Path $here 'profiles\campus.json'
if (-not (Test-Path $campusProfile)) {
  Write-Host '  GAGAL: campus\profiles\campus.json tidak ada' -ForegroundColor Red
  exit 1
}
$campusText = [System.IO.File]::ReadAllText($campusProfile) -replace '^\uFEFF', ''
$config = $campusText | ConvertFrom-Json
if ($RotatorPort -ne 8899) { $config.egress.upstream = "http://127.0.0.1:$RotatorPort" }
Write-NoBom $cfgPath ($config | ConvertTo-Json -Depth 8)
try { $null = Read-Json $cfgPath; Write-Step 'config.json <- profiles\campus.json (http-connect -> rotator, UTF-8 tanpa BOM)' }
catch { Write-Host '  GAGAL: config.json tidak valid' -ForegroundColor Red; exit 1 }
Write-Host '  rotate: di mode http-connect daemon UC memang menulis "rotate disabled by config";' -ForegroundColor DarkGray
Write-Host '          yang memutar IP adalah rotator.js per CONNECT. Cek nyata: campus\pool-status.ps1' -ForegroundColor DarkGray

# 8. restart daemon
if ($NoRestart) {
  Write-Host ''
  Write-Host 'Selesai (tanpa restart). Jalankan ulang daemon agar config ini dipakai.' -ForegroundColor Green
  exit 0
}
Write-Step 'restart daemon'
Get-Process unlimitedcode | Stop-Process -Force
Start-Sleep -Milliseconds 900
$oc = Get-Process opencode | Select-Object -First 1
if (-not $oc) {
  Write-Host '  opencode.exe tidak jalan; daemon akan dihidupkan plugin pada request berikutnya.' -ForegroundColor Yellow
  exit 0
}
Start-Process -FilePath $exe -WindowStyle Hidden -ArgumentList @('daemon', '-parent-pid', "$($oc.Id)") `
  -RedirectStandardOutput (Join-Path $logDir 'daemon.out') -RedirectStandardError (Join-Path $logDir 'daemon.err')
$ok = $false
for ($t = 0; $t -lt 40; $t++) { Start-Sleep -Milliseconds 500; if (Get-DaemonHealth) { $ok = $true; break } }
if (-not $ok) { Write-Host '  daemon tidak menjawab /health - cek logs\unlimitedcode.log' -ForegroundColor Yellow; exit 1 }
Write-Step 'daemon hidup'

if (-not $Quick) {
# 9. bukti lewat proxy UC (jalur yang dipakai opencode)
Write-Host ''
Write-Host '  lewat proxy UnlimitedCode 127.0.0.1:42987:' -ForegroundColor Cyan
for ($n = 1; $n -le 3; $n++) {
  $r = & curl.exe -s -m 45 -x 'http://127.0.0.1:42987' -o NUL -w '%{http_code}|%{time_total}' 'https://models.opencode.ai/' 2>$null
  $parts = "$r" -split '\|'
  Write-Step ("models.opencode.ai attempt {0}: code={1} t={2}s" -f $n, $parts[0], $parts[1])
}
$uc = @()
for ($n = 1; $n -le 3; $n++) {
  $tr = Get-Trace 'http://127.0.0.1:42987'
  if ($tr -and $tr.ip) { $uc += $tr.ip; Write-Step ("exit IP attempt {0}: {1} warp={2}" -f $n, $tr.ip, $tr.warp) }
  else { Write-Step "exit IP attempt $n : kosong" }
}
$ucUniq = @($uc | Sort-Object -Unique)
$ucV6 = @($uc | Where-Object { $_ -match ':' }).Count
Write-Host ''
if ($uc.Count -eq 0) {
  Write-Host 'Tidak ada request yang berhasil lewat proxy - cek campus\logs\rotator.log.' -ForegroundColor Yellow
} elseif ($ucV6 -gt 0 -and $ucUniq.Count -ge 2) {
  Write-Host ("Putusan: opencode keluar lewat IPv6 ({0} IP unik dari {1} request) -> rotasi berlaku per device." -f $ucUniq.Count, $uc.Count) -ForegroundColor Green
} elseif ($ucV6 -gt 0) {
  Write-Host ("Putusan: egress IPv6 ({0}) tetapi belum berubah - naikkan -Devices atau cek rotator.log." -f $uc[0]) -ForegroundColor Yellow
} else {
  Write-Host ("Putusan: egress IPv4 ({0}) - IP dipakai bersama semua device, rotasi tidak menolong 429." -f $uc[0]) -ForegroundColor Yellow
  Write-Host '  Coba mode socks (default) dan pastikan bukan l4-socks / l4-http-proxy.' -ForegroundColor Yellow
}
Write-Host ''
Write-Host 'Matikan pool: pool-off.ps1' -ForegroundColor Green
}

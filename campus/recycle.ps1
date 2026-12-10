#requires -Version 5.1
<#
  recycle.ps1 - putar alamat satu device WARP TANPA mendaftar device baru.

  Ini meniru jalur "recycle" repo unlimitedcode (internal/masque/pool.go +
  client.go enrollNewKey): jumlah device tetap 4, tapi tiap device bisa ganti
  alamat berkali-kali karena Cloudflare mengikat alamat keluar ke KUNCI yang
  di-enroll, bukan ke akun. Langkahnya:

    1. baca id + access_token + private_key dari campus\warp\warp-N.json
    2. buat pasangan kunci P-256 baru (tools\genkey.js)
    3. PATCH https://api.cloudflareclient.com/v0a4471/reg/{id}
         {"key":"<base64 PKIX DER>","key_type":"secp256r1","tunnel_type":"masque"}
       Authorization: Bearer <access_token>
       -> lewat rotator 8899 / device usque yang hidup / HTTPS_PROXY (bisa
          diarahkan manual dengan -Proxy), karena DNS api.cloudflareclient.com
          diblokir di kampus
    4. tulis ulang warp-N.json (private_key baru + endpoint_v4/v6 + ipv4/ipv6
       dari respons), backup dulu ke campus\backup-recycle-<stamp>\
    5. restart HANYA usque device itu (port 1100N) supaya tunnel & alamat
       keluar baru dipakai
    6. ukur alamat keluar lewat SOCKS device itu; terima kalau prefix /64 beda
       dari sebelumnya, belum masuk blacklist, dan tidak dipakai device lain
    7. blacklist prefix lama di campus\warp\burnt.json (kedaluwarsa 00:01 UTC,
       sama seperti repo), catat prefix terakhir di campus\warp\prefixes.json

  Kenapa key_type secp256r1 dan bukan curve25519:
    curve25519 dipakai saat POST /reg (registrasi akun WireGuard baru).
    Device yang dipakai MASQUE memegang kunci P-256 (private_key di warp-N.json
    adalah SEC1 DER P-256, endpoint_pub_key kunci server P-256). Repo juga
    mengirim secp256r1 + tunnel_type masque saat enroll. Body curve25519 untuk
    PATCH /reg akan menolak/mengganti tipe tunnel dan mematikan MASQUE.
    Kalau memang perlu, tetap bisa dipaksa: -KeyType curve25519.

  Contoh:
    powershell -ExecutionPolicy Bypass -File recycle.ps1 -ListBurnt
    powershell -ExecutionPolicy Bypass -File recycle.ps1 -Slot 2 -DryRun
    powershell -ExecutionPolicy Bypass -File recycle.ps1 -Slot 2
    powershell -ExecutionPolicy Bypass -File recycle.ps1 -All
    powershell -ExecutionPolicy Bypass -File recycle.ps1 -Slot 3 -RestartOnly   # tanpa API
    powershell -ExecutionPolicy Bypass -File recycle.ps1 -Slot 1 -Proxy "socks5h://127.0.0.1:11002"
#>
[CmdletBinding()]
param(
  [int[]]$Slot = @(),
  [switch]$All,
  [switch]$DryRun,
  [switch]$RestartOnly,
  [string]$Proxy = '',
  [string]$KeyType = 'secp256r1',
  [int]$MaxTries = 4,
  [int]$ApiTimeoutSec = 30,
  [switch]$SkipChecks,
  [int]$BasePort = 11001,
  [switch]$StartDevice,
  [switch]$KeepRunning,
  [switch]$Quic,
  [switch]$ListBurnt,
  [string]$Reason = '',
  [switch]$Quiet
)

$ErrorActionPreference = 'SilentlyContinue'

$localApp = $env:LOCALAPPDATA
if (-not $localApp) { $localApp = [Environment]::GetFolderPath('LocalApplicationData') }
$ucHome = Join-Path $localApp 'UnlimitedCode'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$tools = Join-Path $here 'tools'
$usque = Join-Path $tools 'usque.exe'
$genkey = Join-Path $tools 'genkey.js'
$warpDir = Join-Path $here 'warp'
$logDir = Join-Path $here 'logs'
$burntFile = Join-Path $warpDir 'burnt.json'
$prefixFile = Join-Path $warpDir 'prefixes.json'
$logFile = Join-Path $logDir 'recycle.log'
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$cfBase = 'https://api.cloudflareclient.com/v0a4471'
$cfUA = 'WARP for Android'
$cfVersion = 'a-6.35-4471'
$rotatorPort = 8899
$daemonProxy = 'http://127.0.0.1:42987'

New-Item -ItemType Directory -Force -Path $warpDir, $logDir | Out-Null

# ---------------------------------------------------------------------------
# util
# ---------------------------------------------------------------------------
function Write-Info([string]$text) { if (-not $Quiet) { Write-Host $text } }
function Write-Step([string]$text) { if (-not $Quiet) { Write-Host "  - $text" } }
function Write-Ok([string]$text) { if (-not $Quiet) { Write-Host "  + $text" -ForegroundColor Green } }
function Write-Warn([string]$text) { if (-not $Quiet) { Write-Host "  ! $text" -ForegroundColor Yellow } }
function Write-Bad([string]$text) { Write-Host "  x $text" -ForegroundColor Red }
function Write-Log([string]$text) {
  $line = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + ' ' + $text
  [System.IO.File]::AppendAllText($logFile, $line + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
}
function Read-Json([string]$path) {
  $raw = [System.IO.File]::ReadAllText($path) -replace '^\uFEFF', ''
  if (-not $raw.Trim()) { return $null }
  return ($raw | ConvertFrom-Json)
}
function Write-NoBom([string]$path, [string]$text) {
  [System.IO.File]::WriteAllText($path, $text, (New-Object System.Text.UTF8Encoding($false)))
}
function Test-Port([int]$port) {
  $c = New-Object System.Net.Sockets.TcpClient
  try { $c.Connect('127.0.0.1', $port); $c.Close(); return $true } catch { return $false } finally { try { $c.Dispose() } catch {} }
}

# NormalizePrefix: ala pool.go. IPv6 -> /64, IPv4 -> apa adanya.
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

function Get-NextResetUTC {
  $now = [DateTime]::UtcNow
  $reset = [DateTime]::new($now.Year, $now.Month, $now.Day, 0, 1, 0, [DateTimeKind]::Utc)
  if (-not ($reset -gt $now)) { $reset = $reset.AddDays(1) }
  return $reset
}

# ---------------------------------------------------------------------------
# blacklist prefix (mirror markBurnt/isBurnt: kedaluwarsa 00:01 UTC, cap 500)
# ---------------------------------------------------------------------------
function Get-Burnt {
  $doc = Read-Json $burntFile
  $map = @{}
  if ($doc -and $doc.prefixes) {
    foreach ($p in $doc.prefixes.PSObject.Properties) { $map[$p.Name] = [int64]$p.Value }
  }
  $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
  foreach ($k in @($map.Keys)) { if ($map[$k] -le $now) { $map.Remove($k) } }
  return $map
}

function Save-Burnt([hashtable]$map) {
  # cap 500 seperti maxBurntEntries di pool.go
  $keys = @($map.Keys)
  if ($keys.Count -gt 500) {
    foreach ($k in ($keys | Select-Object -First ($keys.Count - 500))) { $map.Remove($k) }
  }
  $obj = [ordered]@{ updated = ([DateTime]::UtcNow.ToString('s',[System.Globalization.CultureInfo]::InvariantCulture) + 'Z'); prefixes = [ordered]@{} }
  foreach ($k in ($map.Keys | Sort-Object)) { $obj.prefixes[$k] = [int64]$map[$k] }
  Write-NoBom $burntFile ($obj | ConvertTo-Json -Depth 4)
}

function Add-Burnt([string]$prefix) {
  if (-not $prefix -or $prefix -notmatch ':' ) { return }
  $map = Get-Burnt
  $map[$prefix] = [DateTimeOffset]::new((Get-NextResetUTC)).ToUnixTimeSeconds()
  Save-Burnt $map
  Write-Log ("burnt + {0}" -f $prefix)
}

function Test-Burnt([string]$prefix) {
  if (-not $prefix) { return $false }
  return (Get-Burnt).ContainsKey($prefix)
}

# ---------------------------------------------------------------------------
# catatan prefix terakhir per device (dipakai untuk cek bentrok antar device)
# ---------------------------------------------------------------------------
function Get-PrefixState {
  $doc = Read-Json $prefixFile
  $map = @{}
  if ($doc -and $doc.devices) {
    foreach ($p in $doc.devices.PSObject.Properties) { $map[[int]$p.Name] = $p.Value }
  }
  return $map
}

function Save-PrefixState([hashtable]$map) {
  $obj = [ordered]@{ updated = ([DateTime]::UtcNow.ToString('s',[System.Globalization.CultureInfo]::InvariantCulture) + 'Z'); devices = [ordered]@{} }
  foreach ($k in ($map.Keys | Sort-Object)) {
    $obj.devices["$k"] = [ordered]@{ prefix = $map[$k].prefix; ip = $map[$k].ip; at = $map[$k].at }
  }
  Write-NoBom $prefixFile ($obj | ConvertTo-Json -Depth 4)
}

# ---------------------------------------------------------------------------
# usque process
# ---------------------------------------------------------------------------
function Get-UsquePorts {
  $ports = @()
  foreach ($p in @(Get-CimInstance Win32_Process -Filter "Name='usque.exe'" 2>$null)) {
    $cmd = [string]$p.CommandLine
    if ($cmd -notmatch 'socks') { continue }
    if ($cmd -match '-p\s+(\d+)') { $ports += [int]$Matches[1] }
  }
  return @($ports | Sort-Object -Unique)
}

function Stop-UsqueDevice([int]$port) {
  $n = 0
  foreach ($p in @(Get-CimInstance Win32_Process -Filter "Name='usque.exe'" 2>$null)) {
    if ([string]$p.CommandLine -match ("-p\s+" + $port + "(\s|$)")) { Stop-Process -Id $p.ProcessId -Force; $n++ }
  }
  for ($i = 0; $i -lt 12; $i++) { if (-not (Test-Port $port)) { break }; Start-Sleep -Milliseconds 250 }
  return $n
}

function Start-UsqueDevice([int]$index, [int]$port, [string]$conf) {
  $a = @('socks', '-c', $conf, '-p', "$port", '-b', '127.0.0.1', '--always-reconnect')
  if (-not $Quic) {
    # Sama seperti pool-on/pool-watch: --http2 butuh SNI consumer-masque supaya
    # kunci server cocok dengan pin endpoint_pub_key.
    $a += '--http2'
    $a += @('-s', 'consumer-masque.cloudflareclient.com')
  }
  $log = Join-Path $logDir ("usque-{0}.log" -f $index)
  $err = Join-Path $logDir ("usque-{0}.err" -f $index)
  Remove-Item $log, $err -Force
  Start-Process -FilePath $usque -ArgumentList $a -WorkingDirectory $tools -WindowStyle Hidden `
    -RedirectStandardOutput $log -RedirectStandardError $err | Out-Null
  for ($i = 0; $i -lt 60; $i++) { Start-Sleep -Milliseconds 250; if (Test-Port $port) { return $true } }
  return $false
}

function Get-UsqueTail([int]$index) {
  $parts = @()
  foreach ($name in @("usque-$index.err", "usque-$index.log")) {
    $p = Join-Path $logDir $name
    if (Test-Path $p) {
      $t = @(Get-Content $p -Tail 2 | Where-Object { $_ })
      if ($t.Count -gt 0) { $parts += ("{0}: {1}" -f $name, ($t -join ' | ')) }
    }
  }
  return ($parts -join ' ;; ')
}

# ---------------------------------------------------------------------------
# jalur enroll: rotator -> device usque hidup -> Proxy manual -> langsung
# ---------------------------------------------------------------------------
function Resolve-EnrollProxy([int]$selfPort) {
  if ($Proxy) { return $Proxy }
  if (Test-Port $rotatorPort) { return "http://127.0.0.1:$rotatorPort" }
  $ports = @(Get-UsquePorts | Where-Object { $_ -ne $selfPort })
  if ($ports.Count -gt 0) { return ("socks5h://127.0.0.1:" + $ports[0]) }
  $envProxy = $env:HTTPS_PROXY
  if (-not $envProxy) { $envProxy = $env:https_proxy }
  if ($envProxy) { return $envProxy }
  return 'direct'
}

function Get-KeyPair {
  $raw = & node $genkey 2>$null
  if (-not $raw) { return $null }
  try { return (($raw -join '') | ConvertFrom-Json) } catch { return $null }
}

function Invoke-CfPatch([string]$id, [string]$token, [string]$pubKey, [string]$proxy) {
  $body = [ordered]@{ key = $pubKey; key_type = $KeyType; tunnel_type = 'masque' } | ConvertTo-Json -Compress
  $bodyFile = Join-Path $env:TEMP ("uc-recycle-body-{0}.json" -f $stamp)
  $respFile = Join-Path $env:TEMP ("uc-recycle-resp-{0}.json" -f $stamp)
  Write-NoBom $bodyFile $body
  Remove-Item $respFile -Force
  $curlArgs = @('-sS', '-m', "$ApiTimeoutSec", '-o', $respFile, '-w', '%{http_code}', '-X', 'PATCH',
    '-H', "User-Agent: $cfUA", '-H', "CF-Client-Version: $cfVersion",
    '-H', 'Content-Type: application/json; charset=UTF-8',
    '-H', "Authorization: Bearer $token",
    '--data-binary', "@$bodyFile")
  if ($proxy -eq 'direct') { $curlArgs += @('--noproxy', '*') } else { $curlArgs += @('--proxy', $proxy) }
  $curlArgs += ("$cfBase/reg/$id")
  $out = & curl.exe @curlArgs 2>&1
  $code = ("$out").Trim()
  $text = ''
  if (Test-Path $respFile) { $text = [System.IO.File]::ReadAllText($respFile) }
  Remove-Item $bodyFile, $respFile -Force
  return [pscustomobject]@{ code = $code; body = $text }
}

# ---------------------------------------------------------------------------
# ukur alamat keluar device
# ---------------------------------------------------------------------------
function Get-DeviceEgress([int]$port) {
  for ($i = 0; $i -lt 3; $i++) {
    $r = & curl.exe -s -m 30 -x ("socks5h://127.0.0.1:" + $port) 'https://ipv6.icanhazip.com' 2>$null
    $ip = ("$r").Trim()
    if ($ip -match ':') { return $ip }
    if ($ip -match '^\d{1,3}(\.\d{1,3}){3}$') { return $ip }
    Start-Sleep -Milliseconds 1200
  }
  $tr = & curl.exe -s -m 30 -x ("socks5h://127.0.0.1:" + $port) 'https://www.cloudflare.com/cdn-cgi/trace' 2>$null
  if ($tr) {
    $ip = ($tr | Select-String '^ip=' | Select-Object -First 1) -replace '^ip=|\r|\n', ''
    if ($ip) { return "$ip".Trim() }
  }
  return ''
}

# ---------------------------------------------------------------------------
# -ListBurnt
# ---------------------------------------------------------------------------
if ($ListBurnt) {
  $map = Get-Burnt
  Write-Info 'blacklist prefix (campus\warp\burnt.json):'
  if ($map.Count -eq 0) { Write-Info '  (kosong)' }
  foreach ($k in ($map.Keys | Sort-Object)) {
    $exp = [DateTimeOffset]::FromUnixTimeSeconds($map[$k]).UtcDateTime.ToString('yyyy-MM-dd HH\:mm') + ' UTC'
    Write-Info ("  {0}  s/d {1}" -f $k, $exp)
  }
  $st = Get-PrefixState
  if ($st.Count -gt 0) {
    Write-Info 'prefix terakhir per device (campus\warp\prefixes.json):'
    foreach ($k in ($st.Keys | Sort-Object)) { Write-Info ("  device {0}: {1} ({2})" -f $k, $st[$k].prefix, $st[$k].ip) }
  }
  exit 0
}

# ---------------------------------------------------------------------------
# tentukan slot
# ---------------------------------------------------------------------------
$available = @()
foreach ($f in @(Get-ChildItem -Path $warpDir -Filter 'warp-*.json' -File 2>$null)) {
  if ($f.Name -match '^warp-(\d+)\.json$') { $available += [int]$Matches[1] }
}
$available = @($available | Sort-Object -Unique)
if ($All) { $targets = $available }
elseif ($Slot.Count -gt 0) { $targets = @($Slot | Sort-Object -Unique) }
else { $targets = @($available | Select-Object -First 1) }

if ($targets.Count -eq 0) { Write-Bad 'tidak ada campus\warp\warp-N.json'; exit 1 }
foreach ($t in $targets) {
  if ($available -notcontains $t) { Write-Bad ("warp-{0}.json tidak ada" -f $t); exit 1 }
}
if (-not (Test-Path $usque)) { Write-Bad "usque.exe tidak ada di $tools"; exit 1 }
if (-not $RestartOnly -and -not $DryRun) {
  if (-not (Get-Command node -ErrorAction SilentlyContinue)) { Write-Bad 'node tidak ada di PATH (dibutuhkan untuk generate kunci P-256)'; exit 1 }
  if (-not (Test-Path $genkey)) { Write-Bad "genkey.js tidak ada di $tools"; exit 1 }
}

$proxy = Resolve-EnrollProxy 0
Write-Info 'UnlimitedCode - recycle slot (enroll key, tanpa device baru)'
Write-Step ("slot: {0}" -f ($targets -join ', '))
Write-Step ("jalur enroll: {0}" -f $proxy)
if ($RestartOnly) { Write-Step 'mode: restart-only (tanpa PATCH /reg)' }
if ($DryRun) { Write-Step 'mode: dry-run (tidak ada perubahan)' }
Write-Log ("=== recycle start slot={0} proxy={1} restartOnly={2} dryRun={3} reason={4}" -f ($targets -join ','), $proxy, $RestartOnly, $DryRun, $(if ($Reason) { $Reason } else { '-' }))
if ($Reason) { Write-Step ("alasan: {0}" -f $Reason) }

$backupDir = Join-Path $here ("backup-recycle-$stamp")
$failures = 0
$results = @()

foreach ($n in $targets) {
  $conf = Join-Path $warpDir ("warp-{0}.json" -f $n)
  $port = $BasePort + $n - 1
  $wasRunning = Test-Port $port
  $needStart = $false
  $dev = Read-Json $conf
  if (-not $dev -or -not $dev.id -or -not $dev.access_token) {
    Write-Bad ("device {0}: warp-{0}.json tidak lengkap (id/access_token)" -f $n); $failures++; continue
  }

  Write-Info ''
  Write-Info ("device {0} (port {1})" -f $n, $port)

  # prefix lama: dari device yang hidup, kalau mati dari catatan terakhir
  $oldIp = ''
  if ($wasRunning) { $oldIp = Get-DeviceEgress $port }
  $oldPrefix = Get-Prefix $oldIp
  if (-not $oldPrefix) {
    $ps = Get-PrefixState
    if ($ps.ContainsKey($n)) { $oldPrefix = $ps[$n].prefix; $oldIp = $ps[$n].ip }
  }
  Write-Step ("prefix lama: {0}" -f $(if ($oldPrefix) { "$oldPrefix ($oldIp)" } else { 'tidak diketahui' }))

  $inUse = @()
  $psAll = Get-PrefixState
  foreach ($k in $psAll.Keys) { if ($k -ne $n -and $psAll[$k].prefix) { $inUse += $psAll[$k].prefix } }

  $done = $false
  $newIp = ''; $newPrefix = ''; $rotations = 0; $lastErr = ''

  for ($attempt = 1; $attempt -le [Math]::Max(1, $MaxTries); $attempt++) {
    if ($MaxTries -gt 1) { Write-Step ("percobaan {0}/{1}" -f $attempt, $MaxTries) }

    if ($DryRun) {
      Write-Step 'dry-run: akan PATCH /reg/{id} + tulis warp-N.json + restart device'
      $done = $true; break
    }

    # 1) enroll kunci baru
    if (-not $RestartOnly) {
      $pair = Get-KeyPair
      if (-not $pair) { $lastErr = 'gagal generate kunci P-256 (node/genkey.js)'; Write-Bad $lastErr; break }
      Start-Sleep -Milliseconds 300
      $resp = Invoke-CfPatch $dev.id $dev.access_token $pair.public_key $proxy
      # Proxy bisa "hidup" (port 8899 listen) tapi tidak punya satu pun upstream
      # yang keluar - mis. tiga device mati dan satu-satunya device yang hidup
      # baru saja kena free-limit. Tanpa fallback ini enroll gagal, job burn
      # dianggap gagal, cooldown 600 s dipertahankan, dan tidak ada IP cadangan
      # yang lahir. Jadi kalau proxy membalas 000/502/503/504, ulangi sekali
      # lewat koneksi langsung (api.cloudflareclient.com biasanya terjangkau).
      if ($proxy -ne 'direct' -and $resp.code -match '^(000|502|503|504)$') {
        Write-Warn ("proxy {0} gagal (code {1}); enroll ulang lewat langsung" -f $proxy, $resp.code)
        Write-Log ("device {0} enroll: proxy gagal code={1} -> fallback direct" -f $n, $resp.code)
        $proxy = 'direct'
        $resp = Invoke-CfPatch $dev.id $dev.access_token $pair.public_key $proxy
      }
      $rotations++
      Write-Log ("device {0} enroll attempt={1} code={2}" -f $n, $attempt, $resp.code)
      if ($resp.code -eq '429') {
        $lastErr = 'cloudflare 429 (rate limit)'
        Write-Warn ("{0}; tunggu lalu coba lagi" -f $lastErr)
        Start-Sleep -Seconds (2 * $attempt)
        continue
      }
      if ($resp.code -ne '200') {
        $snippet = ("$($resp.body)").Trim()
        if ($snippet.Length -gt 200) { $snippet = $snippet.Substring(0, 200) }
        $lastErr = ("PATCH /reg/{0} -> HTTP {1} {2}" -f $dev.id, $resp.code, $snippet)
        Write-Bad $lastErr
        if ($resp.code -match '^4') { break }
        continue
      }
      $doc = $null
      try { $doc = ($resp.body | ConvertFrom-Json) } catch { $doc = $null }
      if (-not $doc -or -not $doc.config.peers -or $doc.config.peers.Count -eq 0) {
        $lastErr = 'respons enroll tanpa config.peers'
        Write-Bad $lastErr; break
      }
      $peer = $doc.config.peers[0]
      $epV4 = ("$($peer.endpoint.v4)" -replace '^\[|\]$', '')
      if ($epV4 -match ':\d+$' -and $epV4 -notmatch '^\[.*\]$') { $epV4 = ($epV4 -split ':')[0] }
      $epV6 = ("$($peer.endpoint.v6)" -replace '^\[' , '')
      if ($epV6 -match '^[0-9a-fA-F:]+\]:\d+$') { $epV6 = ($epV6 -replace '\]:\d+$', '') }
      elseif ($epV6 -match '^[0-9a-fA-F:]+:\d+$' -and (($epV6 -split ':').Count -gt 8)) { $epV6 = ($epV6 -replace ':\d+$', '') }

      $newConf = [ordered]@{
        private_key     = $pair.private_key
        endpoint_v4     = $(if ($epV4) { $epV4 } else { $dev.endpoint_v4 })
        endpoint_v6     = $(if ($epV6) { $epV6 } else { $dev.endpoint_v6 })
        endpoint_h2_v4  = $(if ($dev.endpoint_h2_v4) { $dev.endpoint_h2_v4 } else { $epV4 })
        endpoint_h2_v6  = $(if ($dev.endpoint_h2_v6) { $dev.endpoint_h2_v6 } else { '' })
        endpoint_pub_key = $(if ($peer.public_key) { $peer.public_key } else { $dev.endpoint_pub_key })
        id              = $(if ($doc.id) { $doc.id } else { $dev.id })
        access_token    = $dev.access_token
        ipv4            = $(if ($doc.config.interface.addresses.v4) { $doc.config.interface.addresses.v4 } else { $dev.ipv4 })
        ipv6            = $(if ($doc.config.interface.addresses.v6) { $doc.config.interface.addresses.v6 } else { $dev.ipv6 })
      }

      New-Item -ItemType Directory -Force -Path $backupDir | Out-Null
      Copy-Item $conf (Join-Path $backupDir ("warp-{0}.json" -f $n)) -Force
      $tmp = Join-Path $warpDir (".warp-{0}.tmp" -f $n)
      Write-NoBom $tmp ($newConf | ConvertTo-Json -Depth 5)
      Move-Item $tmp $conf -Force
      $dev = Read-Json $conf
      Write-Step ("kunci baru di-enroll; endpoint_v6={0} ipv6={1}" -f $dev.endpoint_v6, $dev.ipv6)
    }

    # 2) restart hanya device ini
    $needStart = $wasRunning -or $StartDevice -or $KeepRunning -or $RestartOnly
    if ($needStart) {
      Stop-UsqueDevice $port | Out-Null
      if (-not (Start-UsqueDevice $n $port $conf)) {
        $lastErr = ("usque device {0} port {1} tidak listen: {2}" -f $n, $port, (Get-UsqueTail $n))
        Write-Bad $lastErr
        continue
      }
      Write-Step 'usque restart: listen'
      $newIp = Get-DeviceEgress $port
    }

    if (-not $newIp) {
      # device tidak dijalankan: pakai alamat interface dari respons sebagai bukti kasar
      $newIp = "$($dev.ipv6)"
      $newPrefix = Get-Prefix $newIp
      if ($RestartOnly) { $lastErr = 'device tidak jalan; -RestartOnly butuh device hidup untuk diukur'; Write-Bad $lastErr; break }
      if (-not $newPrefix -or $newPrefix -eq $oldPrefix) {
        $lastErr = 'alamat interface tidak berubah; jalankan dengan -StartDevice untuk mengukur alamat keluar'
        Write-Warn $lastErr
        continue
      }
      Write-Warn 'device tidak dijalankan (mode home): verifikasi hanya dari respons enroll. Pakai -StartDevice untuk ukur alamat keluar.'
      $done = $true; break
    }

    if ($newIp -notmatch ':') {
      $lastErr = "egress IPv4 ($newIp): tunnel tidak keluar IPv6, rotasi tidak berlaku"
      Write-Warn ("{0}; ulangi" -f $lastErr)
      continue
    }

    $newPrefix = Get-Prefix $newIp
    Write-Step ("alamat keluar baru: {0} ({1})" -f $newIp, $newPrefix)

    if ($newPrefix -eq $oldPrefix) { $lastErr = "prefix sama dengan lama ($newPrefix)"; Write-Warn ("{0}; ulangi" -f $lastErr); continue }
    if (Test-Burnt $newPrefix) { $lastErr = "prefix masuk blacklist ($newPrefix)"; Write-Warn ("{0}; ulangi" -f $lastErr); Add-Burnt $newPrefix; continue }
    if ($inUse -contains $newPrefix) { $lastErr = "prefix dipakai device lain ($newPrefix)"; Write-Warn ("{0}; ulangi" -f $lastErr); Add-Burnt $newPrefix; continue }

    $done = $true
    break
  }

  if ($done) {
    if ($DryRun) {
      Write-Step 'dry-run: tidak menulis burnt.json / prefixes.json'
      $results += [pscustomobject]@{ Slot = $n; Old = $oldPrefix; New = '(dry-run)'; Ip = ''; Enrolls = 0 }
      continue
    }
    if ($oldPrefix) { Add-Burnt $oldPrefix }
    $psn = Get-PrefixState
    if (-not $newPrefix) { $newPrefix = Get-Prefix $newIp }
    $psn[$n] = [pscustomobject]@{ prefix = $newPrefix; ip = $newIp; at = ([DateTime]::UtcNow.ToString('s',[System.Globalization.CultureInfo]::InvariantCulture) + 'Z') }
    Save-PrefixState $psn
    $how = if ($rotations -gt 0) { "enroll ${rotations}x" } else { 'restart-only' }
    Write-Ok ("device {0}: {1} -> {2} ({3})" -f $n, $(if ($oldPrefix) { $oldPrefix } else { '?' }), $newPrefix, $how)
    Write-Log ("device {0} ok old={1} new={2} ip={3} enroll={4} reason={5}" -f $n, $oldPrefix, $newPrefix, $newIp, $rotations, $(if ($Reason) { $Reason } else { '-' }))
    $results += [pscustomobject]@{ Slot = $n; Old = $oldPrefix; New = $newPrefix; Ip = $newIp; Enrolls = $rotations }
  } else {
    $failures++
    Write-Bad ("device {0}: gagal - {1}" -f $n, $lastErr)
    Write-Log ("device {0} FAIL {1}" -f $n, $lastErr)
    $results += [pscustomobject]@{ Slot = $n; Old = $oldPrefix; New = ''; Ip = ''; Enrolls = $rotations }
  }

  # kembalikan keadaan: kalau device tadinya mati dan tidak minta tetap hidup
  if ($needStart -and -not $wasRunning -and -not $KeepRunning) {
    Stop-UsqueDevice $port | Out-Null
    Write-Step 'device dihentikan lagi (tadinya mati; pakai -KeepRunning untuk membiarkan hidup)'
  }
}

Write-Info ''
if ($results.Count -gt 0) {
  Write-Info 'ringkasan:'
  foreach ($r in $results) {
    $tag = if ($r.New) { 'OK  ' } else { 'GAGAL' }
    Write-Info ("  {0} device {1}: {2} -> {3}  ip={4}" -f $tag, $r.Slot, $(if ($r.Old) { $r.Old } else { '?' }), $(if ($r.New) { $r.New } else { '-' }), $(if ($r.Ip) { $r.Ip } else { '-' }))
  }
}

if ($failures -gt 0) { Write-Log ("=== recycle selesai dengan {0} kegagalan" -f $failures) }
else { Write-Log '=== recycle selesai OK' }

if (-not $DryRun -and -not $SkipChecks -and (Test-Port $rotatorPort)) {
  Write-Info ''
  Write-Info 'cek lewat rotator 8899:'
  for ($i = 1; $i -le 2; $i++) {
    $tr = & curl.exe -s -m 40 -x "http://127.0.0.1:$rotatorPort" 'https://www.cloudflare.com/cdn-cgi/trace' 2>$null
    if ($tr) {
      $ip = ($tr | Select-String '^ip=' | Select-Object -First 1) -replace '^ip=|\r|\n', ''
      $warp = ($tr | Select-String '^warp=' | Select-Object -First 1) -replace '^warp=|\r|\n', ''
      if ($ip) { Write-Step ("request {0}: ip={1} warp={2}" -f $i, $ip, $warp) }
    } else { Write-Step "request $i : kosong (upstream error)" }
  }
  # tunnel lama masih memakai alamat lama; tutup supaya CONNECT berikutnya pakai kunci baru
  try { $null = Invoke-RestMethod -Method Post -Uri "http://127.0.0.1:8898/rotate" -TimeoutSec 3 } catch {}
}

if ($failures -gt 0) { exit 1 }
exit 0

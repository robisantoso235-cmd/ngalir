#requires -Version 5.1
<#
  setup.ps1 - pasang NGALIR di laptop baru, satu perintah, tanpa setup manual.

  Contoh:
    powershell -ExecutionPolicy Bypass -File .\setup.ps1
    powershell -ExecutionPolicy Bypass -File .\setup.ps1 -Mode campus
    powershell -ExecutionPolicy Bypass -File .\setup.ps1 -DryRun

  Urutan kerja:
    1. binary          : pakai bin\unlimitedcode.exe bawaan repo (tanpa Go/gh)
    2. install         : binary ke state home + plugin OpenCode + env proxy
    2b. plugin         : timpa plugin dengan versi repo (server, TUI, GUI)
    3. overlay         : salin campus\ ke %LOCALAPPDATA%\UnlimitedCode\campus
    4. usque.exe       : unduh dari release publik kalau belum ada (khusus campus)
    5. config          : tulis config.json dari profiles\home.json kalau belum ada
    6. daemon          : nyalakan + tunggu /health hijau
    7. reconcile       : pilih profil sesuai SSID (atau -Mode campus / -Mode home)
    8. autostart       : watcher wifi jalan tiap login

  Aman dijalankan ulang (repair): file identik dilewati, kredensial WARP,
  log, dan backup yang sudah ada tidak pernah ditimpa atau dihapus.
#>
[CmdletBinding()]
param(
  [string]$Version = '',
  [ValidateSet('auto', 'release', 'source')][string]$From = 'auto',
  [string]$Binary = '',
  [ValidateSet('auto', 'campus', 'home')][string]$Mode = 'auto',
  [switch]$NoUsque,
  [switch]$NoAutostart,
  [switch]$SkipReconcile,
  [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Repo = 'robisantoso235-cmd/ngalir'
$UsqueRepo = 'Diniboy1123/usque'
$StateHome = Join-Path $env:LOCALAPPDATA 'UnlimitedCode'
$CampusHome = Join-Path $StateHome 'campus'
$ConfigBase = if ($env:XDG_CONFIG_HOME) { $env:XDG_CONFIG_HOME } else { Join-Path $HOME '.config' }
$PluginDir = Join-Path $ConfigBase 'opencode\plugins\unlimitedcode'
$Listen = 'http://127.0.0.1:42987'
$Control = 'http://127.0.0.1:42988'
$IsWin = ($env:OS -eq 'Windows_NT')
$Bundled = Join-Path $PSScriptRoot 'bin\unlimitedcode.exe'

function Step([string]$Text) { Write-Host "`n==> $Text" -ForegroundColor Cyan }
function Ok([string]$Text) { Write-Host "    ok  $Text" -ForegroundColor Green }
function Info([string]$Text) { Write-Host "    -   $Text" -ForegroundColor Gray }
function Warn([string]$Text) { Write-Host "    !   $Text" -ForegroundColor Yellow }
function Fail([string]$Text) { Write-Host "    x   $Text" -ForegroundColor Red; exit 1 }

function Invoke-Dry([string]$Text) {
  Write-Host "    >   $Text" -ForegroundColor DarkYellow
}

function Test-Same([string]$A, [string]$B) {
  if (-not (Test-Path -LiteralPath $A) -or -not (Test-Path -LiteralPath $B)) { return $false }
  return (Get-FileHash -LiteralPath $A -Algorithm SHA256).Hash -eq (Get-FileHash -LiteralPath $B -Algorithm SHA256).Hash
}

function Get-Go {
  $cmd = Get-Command go -ErrorAction SilentlyContinue
  if ($cmd) { return $cmd.Source }
  return $null
}

function Get-Gh {
  $cmd = Get-Command gh -ErrorAction SilentlyContinue
  if ($cmd) { return $cmd.Source }
  return $null
}

# ---------------------------------------------------------------- binary ----

function Build-FromSource([string]$Go, [string]$DestDir, [string]$Ver) {
  if (-not $Ver) { $Ver = '0.3.6' }
  $out = Join-Path $DestDir 'unlimitedcode.exe'
  Step "build dari source (Go $(& $Go version))"
  if ($DryRun) { Invoke-Dry "go build -o $out ./cmd/unlimitedcode"; return $out }
  New-Item -ItemType Directory -Force -Path $DestDir | Out-Null
  Push-Location $PSScriptRoot
  try {
    & $Go build -trimpath -ldflags "-s -w -X main.version=$Ver" -o $out ./cmd/unlimitedcode
    if ($LASTEXITCODE -ne 0) { Fail "go build gagal (butuh Go 1.25+)" }
  } finally { Pop-Location }
  return $out
}

function Download-Release([string]$DestDir) {
  $gh = Get-Gh
  if (-not $gh) { return $null }
  Step "ambil binary dari release $Repo"
  $tagArgs = @()
  if ($Version) {
    $tag = if ($Version.StartsWith('v')) { $Version } else { "v$Version" }
    $tagArgs = @($tag)
  }
  if ($DryRun) {
    Invoke-Dry "gh release download $($tagArgs -join ' ') --repo $Repo --pattern '*windows_amd64.exe' --dir $DestDir"
    return (Join-Path $DestDir 'unlimitedcode_dryrun_windows_amd64.exe')
  }
  Ok "mengunduh aset release $Repo"
  New-Item -ItemType Directory -Force -Path $DestDir | Out-Null
  Push-Location $DestDir
  try {
    & $gh release download @tagArgs --repo $Repo --pattern '*windows_amd64.exe' --clobber 2>&1 | ForEach-Object { Info $_ }
    if ($LASTEXITCODE -ne 0) { return $null }
  } finally { Pop-Location }
  $asset = Get-ChildItem -LiteralPath $DestDir -Filter '*windows_amd64.exe' -File |
    Sort-Object LastWriteTime -Descending | Select-Object -First 1
  if (-not $asset) { return $null }
  return $asset.FullName
}

function Resolve-Binary {
  if ($Binary) {
    if (-not (Test-Path -LiteralPath $Binary)) { Fail "binary tidak ada: $Binary" }
    Ok "pakai binary lokal $(Resolve-Path -LiteralPath $Binary)"
    return (Resolve-Path -LiteralPath $Binary).Path
  }

  if ($From -eq 'auto' -and (Test-Path -LiteralPath $Bundled)) {
    $ver = ''
    if (-not $DryRun) {
      try { $ver = (& $Bundled version 2>$null) -join '' } catch { }
    }
    Ok "pakai binary bawaan repo$(if ($ver) { " v$ver" })"
    return $Bundled
  }

  $tmp = Join-Path $env:TEMP 'ngalir-setup'
  $go = Get-Go

  if ($From -eq 'source') {
    if (-not $go) { Fail "Go tidak ada di PATH (dibutuhkan untuk -From source)" }
    return (Build-FromSource $go $tmp $Version)
  }

  if ($From -eq 'release' -or -not $go) {
    $bin = Download-Release $tmp
    if ($bin) {
      if (-not $DryRun) { Ok "siap: $(Split-Path -Leaf $bin)" }
      return $bin
    }
    if (-not $go) {
      Fail "tidak bisa ambil release (gh belum login / belum ada release) dan Go tidak ada.`n        Pasang gh lalu 'gh auth login', atau pasang Go 1.25+ lalu ulangi."
    }
    Warn "release tidak tersedia, jatuh ke build source"
  }

  return (Build-FromSource $go $tmp $Version)
}

# ---------------------------------------------------------------- plugin ----

$PluginMap = [ordered]@{
  'unlimitedcode.ts'    = 'server.ts'
  'tui.tsx'             = 'tui.tsx'
  'gui-experimental.js' = 'gui-experimental.js'
}

function Update-PluginFiles {
  Step "plugin dari repo ke $PluginDir"
  if ($DryRun) { Invoke-Dry "salin server.ts, tui.tsx, gui-experimental.js"; return }
  New-Item -ItemType Directory -Force -Path $PluginDir | Out-Null
  $changed = 0
  foreach ($name in $PluginMap.Keys) {
    $src = Join-Path $PSScriptRoot "plugin\$name"
    if (-not (Test-Path -LiteralPath $src)) { continue }
    $dst = Join-Path $PluginDir $PluginMap[$name]
    if (Test-Same $src $dst) { continue }
    Copy-Item -LiteralPath $src -Destination $dst -Force
    $changed++
  }
  Ok "$changed file diperbarui (sisanya sudah sama)"
}

# --------------------------------------------------------------- overlay ----

$OverlayFiles = @(
  'README.md'
  'CEK-KAMPUS.cmd'
  'diagnosa.ps1'
  'pool-off.ps1'
  'pool-on.ps1'
  'pool-status.ps1'
  'recycle.ps1'
  'rotator.js'
  'wifi-mode.cmd'
  'wifi-mode.ps1'
)

function Copy-Overlay {
  Step "salin overlay campus ke $CampusHome"
  if ($DryRun) { Invoke-Dry "salin $($OverlayFiles.Count) file + profiles\*.json + tools\genkey.js"; return }
  New-Item -ItemType Directory -Force -Path $CampusHome, (Join-Path $CampusHome 'profiles'), (Join-Path $CampusHome 'tools') | Out-Null

  $copied = 0
  foreach ($name in $OverlayFiles) {
    $src = Join-Path $PSScriptRoot "campus\$name"
    if (-not (Test-Path -LiteralPath $src)) { continue }
    $dst = Join-Path $CampusHome $name
    if (Test-Same $src $dst) { continue }
    Copy-Item -LiteralPath $src -Destination $dst -Force
    $copied++
  }
  foreach ($profile in Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot 'campus\profiles') -Filter '*.json' -File) {
    $dst = Join-Path $CampusHome ('profiles\' + $profile.Name)
    if (Test-Same $profile.FullName $dst) { continue }
    Copy-Item -LiteralPath $profile.FullName -Destination $dst -Force
    $copied++
  }
  $genkey = Join-Path $PSScriptRoot 'campus\tools\genkey.js'
  if (Test-Path -LiteralPath $genkey) {
    $dst = Join-Path $CampusHome 'tools\genkey.js'
    if (-not (Test-Same $genkey $dst)) { Copy-Item -LiteralPath $genkey -Destination $dst -Force; $copied++ }
  }
  Ok "$copied file diperbarui (sisanya sudah sama)"
}

# ---------------------------------------------------------------- config ----

function Ensure-Config {
  $cfg = Join-Path $StateHome 'config.json'
  Step "config.json di $StateHome"
  if (Test-Path -LiteralPath $cfg) { Ok 'sudah ada, tidak disentuh'; return }
  $src = Join-Path $CampusHome 'profiles\home.json'
  if ($DryRun) { Invoke-Dry "copy profiles\home.json -> config.json"; return }
  if (-not (Test-Path -LiteralPath $src)) { Warn 'profil home tidak ada, daemon akan pakai default'; return }
  Copy-Item -LiteralPath $src -Destination $cfg -Force
  Ok 'dibuat dari profil home'
}

# ----------------------------------------------------------------- usque ----

function Ensure-Usque {
  $exe = Join-Path $CampusHome 'tools\usque.exe'
  Step "usque.exe (transport HTTP/2 untuk wifi kampus)"
  if (Test-Path -LiteralPath $exe) { Ok 'sudah ada'; return }
  if ($NoUsque) { Warn 'dilewati (-NoUsque): mode campus tidak akan hidup'; return }
  if ($DryRun) { Invoke-Dry "unduh release $UsqueRepo (windows_amd64) -> tools\usque.exe"; return }
  try {
    $headers = @{ 'User-Agent' = 'ngalir-setup' }
    $rel = Invoke-RestMethod -Uri "https://api.github.com/repos/$UsqueRepo/releases/latest" -Headers $headers -TimeoutSec 30
    $asset = $rel.assets | Where-Object { $_.name -match '_windows_amd64\.zip$' } | Select-Object -First 1
    if (-not $asset) { Warn 'aset usque windows_amd64 tidak ditemukan'; return }
    $tmp = Join-Path $env:TEMP 'ngalir-usque'
    New-Item -ItemType Directory -Force -Path $tmp | Out-Null
    $zip = Join-Path $tmp $asset.name
    Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $zip -Headers $headers -TimeoutSec 120
    Expand-Archive -LiteralPath $zip -DestinationPath $tmp -Force
    $found = Get-ChildItem -LiteralPath $tmp -Filter 'usque*.exe' -File -Recurse | Select-Object -First 1
    if (-not $found) { Warn 'usque.exe tidak ada di dalam zip'; return }
    Copy-Item -LiteralPath $found.FullName -Destination $exe -Force
    Ok "usque $($rel.tag_name) siap di $exe"
  } catch {
    Warn "gagal unduh usque: $($_.Exception.Message)"
    Warn 'mode home tetap jalan; taruh usque.exe manual di campus\tools kalau butuh campus'
  }
}

# ---------------------------------------------------------------- daemon ----

function Start-Daemon {
  $exe = Join-Path $StateHome 'unlimitedcode.exe'
  Step 'daemon'
  if (-not (Test-Path -LiteralPath $exe)) { Fail "binary belum terpasang: $exe" }
  if ($DryRun) { Invoke-Dry "start $exe daemon; tunggu $Control/health"; return }
  if (Test-Health) { Ok 'sudah jalan'; return }
  Start-Process -FilePath $exe -ArgumentList 'daemon' -WindowStyle Hidden | Out-Null
  for ($i = 0; $i -lt 60; $i++) {
    Start-Sleep -Milliseconds 500
    if (Test-Health) { Ok "hidup di $Listen"; return }
  }
  Warn "daemon belum menjawab di $Control (cek $StateHome\logs)"
}

function Get-Token {
  $path = Join-Path $StateHome 'control.token'
  if (-not (Test-Path -LiteralPath $path)) { return $null }
  return (Get-Content -LiteralPath $path -Raw).Trim()
}

function Test-Health {
  $token = Get-Token
  if (-not $token) { return $false }
  try {
    $null = Invoke-RestMethod -Uri "$Control/health" -Headers @{ Authorization = "Bearer $token" } -TimeoutSec 3
    return $true
  } catch { return $false }
}

# ------------------------------------------------------------- reconcile ----

function Invoke-Reconcile {
  $wifiScript = Join-Path $CampusHome 'wifi-mode.ps1'
  Step 'cocokkan profil dengan SSID'
  if ($SkipReconcile) { Warn 'dilewati (-SkipReconcile)'; return }
  if (-not (Test-Path -LiteralPath $wifiScript)) { Warn 'wifi-mode.ps1 belum ada'; return }
  $argv = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $wifiScript, '-Once')
  if ($Mode -ne 'auto') { $argv += @('-Mode', $Mode) }
  if ($DryRun) { Invoke-Dry "powershell $($argv -join ' ')"; return }
  & powershell @argv
  if ($LASTEXITCODE -ne 0) { Warn "wifi-mode keluar dengan kode $LASTEXITCODE"; return }
  Ok 'profil aktif sudah disesuaikan'
}

# ------------------------------------------------------------- autostart ----

function Install-Autostart {
  if (-not $IsWin) { return }
  $startup = [Environment]::GetFolderPath('Startup')
  $cmd = Join-Path $startup 'NGALIR-WiFi.cmd'
  Step "autostart watcher wifi di $startup"
  if ($NoAutostart) { Warn 'dilewati (-NoAutostart)'; return }
  $legacy = Join-Path $startup 'UnlimitedCode-WiFi.cmd'
  if ($DryRun) {
    Invoke-Dry "tulis $cmd"
    if (Test-Path -LiteralPath $legacy) { Invoke-Dry "hapus watcher lama $legacy" }
    return
  }
  $body = @(
    '@echo off',
    'set "PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"',
    '"%PS%" -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%LOCALAPPDATA%\UnlimitedCode\campus\wifi-mode.ps1"'
  ) -join "`r`n"
  Set-Content -LiteralPath $cmd -Value $body -Encoding ASCII
  if (Test-Path -LiteralPath $legacy) {
    Remove-Item -LiteralPath $legacy -Force
    Ok 'watcher lama dihapus (hindari dua watcher)'
  }
  Ok 'terpasang'
}

# ---------------------------------------------------------------- report ----

function Show-Summary {
  Step 'ringkasan'
  $exe = Join-Path $StateHome 'unlimitedcode.exe'
  if (Test-Path -LiteralPath $exe) {
    try { Info "binary   $exe (v$((& $exe version 2>$null) -join ''))" } catch { Info "binary   $exe" }
  }
  Info "plugin   $PluginDir"
  Info "proxy    $Listen  -> OpenCode service env"
  $cfg = Join-Path $StateHome 'config.json'
  if (Test-Path -LiteralPath $cfg) {
    try {
      $doc = Get-Content -LiteralPath $cfg -Raw | ConvertFrom-Json
      $mode = $doc.egress.mode
      if ($doc.egress.upstream) { $mode = "$mode -> $($doc.egress.upstream)" }
      Info "egress   $mode"
    } catch { }
  }
  if (Test-Health -and -not $DryRun) {
    $token = Get-Token
    try {
      $st = Invoke-RestMethod -Uri "$Control/status" -Headers @{ Authorization = "Bearer $token" } -TimeoutSec 5
      $ip = '-'
      if ($st.pool -and $st.pool.active_ip) { $ip = $st.pool.active_ip }
      Info "daemon   v$($st.version) | uptime $($st.uptime_seconds)s | ip $ip"
    } catch { }
  }
  Write-Host ''
  if ($DryRun) {
    Write-Host '  Dry run selesai - tidak ada yang diubah.' -ForegroundColor DarkYellow
    return
  }
  Write-Host '  Siap dipakai.' -ForegroundColor Green
  Write-Host '  1. Restart OpenCode (plugin baru dibaca saat start).' -ForegroundColor Gray
  Write-Host '  2. Di OpenCode: /ngalir untuk menu, /ngalir-stats untuk statistik.' -ForegroundColor Gray
  Write-Host '  3. Kalau pindah jaringan, watcher otomatis ganti profil.' -ForegroundColor Gray
}

# ------------------------------------------------------------------ main ----

Write-Host ''
Write-Host '  NGALIR setup - By @robims' -ForegroundColor White
Write-Host "  repo   $Repo" -ForegroundColor DarkGray
Write-Host "  state  $StateHome" -ForegroundColor DarkGray
if ($DryRun) { Write-Host '  mode   DRY RUN (tanpa perubahan)' -ForegroundColor DarkYellow }

if (-not $IsWin) {
  Fail 'script ini untuk Windows. Di Linux/macOS: go build -o unlimitedcode ./cmd/unlimitedcode && ./unlimitedcode install'
}

Step 'cek lingkungan'
Info "PowerShell $($PSVersionTable.PSVersion)"
if (Get-Go) { Info "go       $(Get-Go)" } else { Info 'go       tidak ada (pakai binary bawaan)' }
if (Get-Gh) { Info "gh       $(Get-Gh)" } else { Info 'gh       tidak ada' }
if (Test-Path -LiteralPath (Join-Path $StateHome 'config.json')) { Info 'status   instalasi lama terdeteksi (mode repair)' }
if (Test-Path -LiteralPath (Join-Path $HOME '.config\opencode')) { Info 'opencode terdeteksi' } else { Warn 'folder ~/.config/opencode belum ada: pasang OpenCode dulu' }
if (Get-Command node -ErrorAction SilentlyContinue) { Info "node     $((node --version))" } else { Warn 'node tidak ada: mode home tetap jalan, pool campus (rotator.js) tidak' }

$bin = Resolve-Binary

Step 'install plugin + env proxy OpenCode'
if ($DryRun) {
  Invoke-Dry "& '$bin' install"
} else {
  & $bin install
  if ($LASTEXITCODE -ne 0) { Fail 'install gagal' }
}

Update-PluginFiles
Copy-Overlay
Ensure-Config
Ensure-Usque
Start-Daemon
Invoke-Reconcile
Install-Autostart
Show-Summary

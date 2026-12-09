#requires -Version 5.1
<#
  pool-off.ps1 - hentikan pool rotasi (usque socks + rotator) dan kembalikan config.

  Urutan:
    1. stop rotator.js dan semua usque socks
    2. kembalikan config.json dari backup-pool-* terbaru
    3. restart daemon UnlimitedCode

  Setelah ini config kembali ke profil "home" (default repo, masque/QUIC).
  Untuk masuk profil kampus lagi: pool-on.ps1 (atau biarkan wifi-mode.ps1 yang
  melakukannya otomatis saat SSID kampus terdeteksi).
#>
[CmdletBinding()]
param([switch]$NoRestart)

$ErrorActionPreference = 'SilentlyContinue'
$localApp = $env:LOCALAPPDATA
if (-not $localApp) { $localApp = [Environment]::GetFolderPath('LocalApplicationData') }
$ucHome = Join-Path $localApp 'UnlimitedCode'
$exe = Join-Path $ucHome 'unlimitedcode.exe'
$cfgPath = Join-Path $ucHome 'config.json'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path

function Write-Step([string]$t) { Write-Host "  - $t" }
function Get-DaemonHealth {
  try { (Invoke-RestMethod -Uri 'http://127.0.0.1:42988/health' -TimeoutSec 1).ok } catch { $false }
}

Write-Host 'UnlimitedCode - matikan pool rotasi' -ForegroundColor Green

$killed = 0
foreach ($p in @(Get-CimInstance Win32_Process -Filter "Name='node.exe'" | Where-Object { $_.CommandLine -match 'rotator\.js' })) {
  Stop-Process -Id $p.ProcessId -Force; $killed++
}
foreach ($p in @(Get-CimInstance Win32_Process -Filter "Name='usque.exe'" | Where-Object { $_.CommandLine -match 'socks|http-proxy' })) {
  Stop-Process -Id $p.ProcessId -Force; $killed++
}
Write-Step "proses pool dihentikan ($killed)"
Remove-Item (Join-Path $here 'pool-status.json') -Force
Start-Sleep -Milliseconds 400
$left = @(netstat -ano | Select-String ':8899\s' | Select-String 'LISTENING').Count
if ($left -gt 0) { Write-Step 'rotator masih listen di 8899 - tunggu sebentar / cek Task Manager' }

function Write-NoBom([string]$path, [string]$text) {
  [System.IO.File]::WriteAllText($path, $text, (New-Object System.Text.UTF8Encoding($false)))
}

# Kembalikan profil "home" repo (config.example.json), bukan config pool terakhir.
# pool-off dipakai baik manual maupun saat SSID pindah ke wifi biasa.
$homeProfile = Join-Path $here 'profiles\home.json'
if (Test-Path $homeProfile) {
  $text = [System.IO.File]::ReadAllText($homeProfile) -replace '^\uFEFF', ''
  $obj = $text | ConvertFrom-Json
  Write-NoBom $cfgPath ($obj | ConvertTo-Json -Depth 8)
  Write-Step 'config <- profiles\home.json (default repo: masque, rotate ON)'
} else {
  $baseline = Join-Path $here 'config.baseline.json'
  if (Test-Path $baseline) {
    Copy-Item $baseline $cfgPath -Force
    Write-Step 'config dikembalikan dari campus\config.baseline.json'
  } else {
    Write-Step 'profil home & baseline tidak ada: config dibiarkan apa adanya'
  }
}

try {
  $eg = (Get-Content $cfgPath -Raw | ConvertFrom-Json).egress
  Write-Step "egress sekarang: $($eg.mode)"
} catch { Write-Step 'config tidak bisa dibaca setelah restore' }

if ($NoRestart) { Write-Host 'Selesai (tanpa restart).' -ForegroundColor Green; exit 0 }

Get-Process unlimitedcode | Stop-Process -Force
Start-Sleep -Milliseconds 900
$oc = Get-Process opencode | Select-Object -First 1
if (-not $oc) { Write-Host '  opencode.exe tidak jalan; daemon menyala lagi pada request berikutnya.' -ForegroundColor Yellow; exit 0 }
Start-Process -FilePath $exe -WindowStyle Hidden -ArgumentList @('daemon', '-parent-pid', "$($oc.Id)") `
  -RedirectStandardOutput (Join-Path $here 'logs\daemon.out') -RedirectStandardError (Join-Path $here 'logs\daemon.err')
$ok = $false
for ($t = 0; $t -lt 40; $t++) { Start-Sleep -Milliseconds 500; if (Get-DaemonHealth) { $ok = $true; break } }
if ($ok) { Write-Step 'daemon hidup lagi' } else { Write-Host '  daemon belum menjawab /health' -ForegroundColor Yellow }
Write-Host ''
Write-Host 'Pool mati. Config kembali ke profil home (default repo).' -ForegroundColor Green

@echo off
setlocal
title UnlimitedCode - KAMPUS (pool http2)
cd /d "%~dp0"

echo.
echo ============================================================
echo  UnlimitedCode - wifi kampus
echo ============================================================
echo  1. Nyalakan profil kampus  (pool-on.ps1 -Http2)
echo  2. Kembali ke profil home  (pool-off.ps1 = default repo)
echo  3. Switcher sekali jalan   (wifi-mode.ps1 -Once)
echo  4. Status pool             (pool-status.ps1)
echo  5. Diagnosa state          (diagnosa.ps1, read-only)
echo  6. Recycle satu device     (recycle.ps1: kunci baru, tanpa device baru)
echo  7. Blacklist prefix        (recycle.ps1 -ListBurnt)
echo ============================================================
echo  Switcher otomatis: Campus\wifi-mode.cmd
echo    SSID kampus      -> http2 (usque socks --http2 + rotator 8899)
echo    SSID wifi biasa  -> default repo (masque/QUIC, rotate ON)
echo ============================================================
set /p pilih="Pilih 1/2/3/4/5/6/7 [3]: "
if "%pilih%"=="" set pilih=3

if "%pilih%"=="1" goto poolon
if "%pilih%"=="2" goto pooloff
if "%pilih%"=="3" goto switch
if "%pilih%"=="4" goto status
if "%pilih%"=="5" goto diagnosa
if "%pilih%"=="6" goto recycle
if "%pilih%"=="7" goto burnt

echo Pilihan tidak dikenal.
goto akhir

:poolon
echo.
echo == Menyalakan pool: 4 device WARP + usque --http2 + rotator + config kampus ==
echo == Jangan tutup jendela ini sampai selesai. ==
echo.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0pool-on.ps1" -Http2
goto akhir

:pooloff
echo.
echo == Mematikan pool dan mengembalikan profil home (default repo) ==
echo.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0pool-off.ps1"
goto akhir

:switch
echo.
echo == Switcher: baca SSID, terapkan profil yang seharusnya, lalu verifikasi ==
echo.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0wifi-mode.ps1" -Once
goto akhir

:status
echo.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0pool-status.ps1"
echo.
echo State switcher: ..\campus\logs\wifi-mode.state.json
type "%~dp0logs\wifi-mode.state.json" 2>nul
goto akhir

:diagnosa
echo.
echo == Diagnosa (read-only): SSID, config vs profil, daemon, pool, jalur nyata. ==
echo.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0diagnosa.ps1"
goto akhir

:recycle
echo.
echo == Recycle satu device: PATCH /reg/{id} (kunci baru), tulis warp-N.json, restart usque ==
echo == Jumlah device tetap; alamat keluar dan prefix /64 berubah. ==
echo.
set /p slot="Nomor device (1-4) [1]: "
if "%slot%"=="" set slot=1
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0recycle.ps1" -Slot %slot%
goto akhir

:burnt
echo.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0recycle.ps1" -ListBurnt
goto akhir

:akhir
echo.
pause
endlocal

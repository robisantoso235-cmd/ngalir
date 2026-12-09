@echo off
rem Watcher transport WARP: UNDIPConnect -> HTTP/2, wifi lain -> QUIC.
rem Tutup dengan: powershell -NoProfile -Command "Get-CimInstance Win32_Process | ? { $_.CommandLine -match 'wifi-mode.ps1' } | % { Stop-Process -Id $_.ProcessId -Force }"
start "wifi-mode" /min powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0wifi-mode.ps1" %*

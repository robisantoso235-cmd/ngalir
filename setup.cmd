@echo off
rem Bootstrap NGALIR di laptop baru: klik dua kali, atau jalankan dari terminal
rem dengan argumen tambahan (contoh: setup.cmd -Campus).
setlocal
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0setup.ps1" %*
set "CODE=%ERRORLEVEL%"
echo.
if not "%CODE%"=="0" (
  echo Setup gagal dengan kode %CODE%.
)
pause
endlocal
exit /b %CODE%

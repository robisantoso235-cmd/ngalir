' pool-watch.vbs - penjaga pool tanpa jendela, sekaligus penjaga dari penjaga.
'
' Kenapa ada loop: pool-watch.ps1 bisa berhenti (crash .NET, dibunuh proses lain,
' atau logon berikutnya belum jalan). Tanpa loop, supervisor ini mati diam dan
' pool baru dijaga lagi saat logon. Loop di bawah memeriksa tiap 15 detik dan
' hanya menyalakan instance baru kalau memang belum ada yang jalan, jadi tidak
' pernah ada dua supervisor yang berebut config.
'
' Dipakai autostart NGALIR-PoolWatch.cmd (Startup, user-level, tanpa admin) dan
' bisa dijalankan manual: wscript.exe pool-watch.vbs
Set sh = CreateObject("WScript.Shell")
base = Left(WScript.ScriptFullName, InStrRev(WScript.ScriptFullName, "\"))
ps = "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & base & "pool-watch.ps1"""

Function PoolWatchRunning()
  PoolWatchRunning = False
  On Error Resume Next
  Set svc = GetObject("winmgmts:\\.\root\cimv2")
  Set procs = svc.ExecQuery("SELECT CommandLine FROM Win32_Process WHERE Name='powershell.exe'")
  For Each p In procs
    If InStr(LCase(p.CommandLine), "pool-watch.ps1") > 0 Then PoolWatchRunning = True
  Next
  On Error GoTo 0
End Function

Do
  If Not PoolWatchRunning() Then
    ' Run(..., 0, True) = tanpa jendela, tunggu sampai supervisor berhenti.
    sh.Run ps, 0, True
    ' Beri jeda supaya kalau pool-watch langsung keluar (mis. mutex: instance
    ' lain sudah jalan) loop ini tidak berputar tiap detik.
    WScript.Sleep 60000
  Else
    WScript.Sleep 15000
  End If
Loop

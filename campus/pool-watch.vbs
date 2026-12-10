' pool-watch.vbs - penjaga pool tanpa jendela, sekaligus penjaga dari penjaga.
'
' Kenapa ada loop: pool-watch.ps1 bisa berhenti (crash .NET, dibunuh proses lain,
' atau logon berikutnya belum jalan). Tanpa loop, supervisor ini mati diam dan
' pool baru dijaga lagi saat logon. Loop di bawah memeriksa tiap 15 detik dan
' hanya menyalakan instance baru kalau memang belum ada yang jalan, jadi tidak
' pernah ada dua supervisor yang berebut config.
'
' Satu guard saja: autostart, setup.ps1, dan klik manual bisa memanggil file ini
' berkali-kali. Tanpa kunci, tiap pemanggilan meninggalkan satu wscript.exe yang
' berputar tiap 15 detik (pernah menumpuk 8 proses). Kunci memakai file lock di
' folder logs; handle ditutup otomatis oleh OS kalau guard ini mati.
'
' Dipakai autostart NGALIR-PoolWatch.cmd (Startup, user-level, tanpa admin) dan
' bisa dijalankan manual: wscript.exe pool-watch.vbs
On Error Resume Next
Set fso = CreateObject("Scripting.FileSystemObject")
Set sh = CreateObject("WScript.Shell")
base = Left(WScript.ScriptFullName, InStrRev(WScript.ScriptFullName, "\"))
logs = base & "logs"
If Not fso.FolderExists(logs) Then fso.CreateFolder logs

Set lockFile = fso.OpenTextFile(logs & "\pool-watch.vbs.lock", 2, True)
If Err.Number <> 0 Then
  ' Guard lain sudah memegang kunci: keluar tanpa suara.
  WScript.Quit 0
End If
lockFile.WriteLine "pid-ish " & Now
On Error GoTo 0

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
    ' lain sudah jalan) loop ini tidak berputar tiap detik. 10 detik, bukan 60:
    ' kalau supervisor mati mendadak, jeda ini yang menentukan berapa lama pool
    ' dibiarkan tanpa penjaga.
    WScript.Sleep 10000
  Else
    WScript.Sleep 15000
  End If
Loop

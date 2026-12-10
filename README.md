# NGALIR

**By @robims**

Satu tujuan: **bikin OpenCode terus mengalir**. Limit per-IP, balasan `429`, dan
jaringan kampus yang memblokir QUIC bukan lagi tembok — NGALIR memutar alamat
keluar dan memilih transport yang lolos, otomatis, tanpa mengubah cara pakai
OpenCode.

## Pasang: sekali jalan

Windows + OpenCode sudah terpasang. Tidak perlu Go, tidak perlu `gh`.

```powershell
git clone https://github.com/robisantoso235-cmd/ngalir.git
cd ngalir
.\setup.cmd
```

Tanpa git: **Code → Download ZIP**, ekstrak, klik dua kali `setup.cmd`.
Repo privat, jadi minta akses dulu (Settings → Collaborators) sebelum clone.

Yang dikerjakan `setup.ps1` dalam satu tarikan napas:

1. pasang binary bawaan repo (`bin\unlimitedcode.exe`) + plugin ke OpenCode;
2. tulis `HTTPS_PROXY`/`HTTP_PROXY`/`NO_PROXY` ke service OpenCode;
3. salin overlay campus ke `%LOCALAPPDATA%\UnlimitedCode\campus`;
4. unduh `usque.exe` (transport HTTP/2) kalau belum ada;
5. buat `config.json` dari profil home kalau belum ada;
6. nyalakan daemon dan tunggu `/health` hijau;
7. cocokkan profil dengan SSID sekarang (rumah → MASQUE, `UNDIPConnect` → HTTP/2);
8. pasang watcher wifi + penjaga pool di Startup (otomatis tiap login);
9. **nyalakan kedua watcher sekarang juga**, tanpa perlu logout;
10. verifikasi jalur keluar: request lewat `127.0.0.1:42987` harus dapat IP publik.

Selesai itu **restart OpenCode sekali**, lalu `/ngalir`.

Opsi: `-Campus` (pintasan `-Mode campus`), `-Mode campus|home` paksa profil,
`-DryRun` lihat rencana tanpa mengubah, `-From source` build sendiri (butuh Go
1.25+), `-Binary <path>` pakai exe lain, `-NoUsque`, `-NoAutostart`,
`-NoWatchers`, `-SkipReconcile`.

Aman diulang kapan saja (repair/update): file yang sudah sama dilewati, kredensial
WARP, log, dan backup tidak pernah ditimpa.

## Hambatan yang dijawab

| Hambatan | Yang dilakukan NGALIR |
| --- | --- |
| Limit / kuota per-IP, `429` berulang | rotasi egress: alamat keluar berganti, request diulang lewat IP baru |
| Prefix WARP terbakar (`burnt`) | pool MASQUE 2 slot, prefix `/64` baru diukur sebelum dipakai |
| UDP 443 diblok (`UNDIPConnect`) | pindah ke HTTP/2: `usque socks --http2` + rotator 8899 |
| Sesi putus saat IP berganti | bridge retry: request diulang, id sesi OpenCode dipertahankan |
| Pindah wifi rumah <-> kampus | watcher SSID menulis profil yang cocok, tanpa intervensi |

## Cara kerja

```text
OpenCode --CONNECT--> 127.0.0.1:42987 (daemon)
                        |- home   : MASQUE QUIC/HTTP3, pool 2 slot, rotate ON
                        '- campus : usque socks --http2 (4 device)
                                    -> rotator 127.0.0.1:8899 (round-robin per CONNECT)
control API 127.0.0.1:42988: /health /status /rotate /event
```

- Balasan `429` dari provider memicu rotasi: plugin menembak `/rotate` ke daemon
  (home) atau ke rotator 8898 (campus), lalu request yang gagal diulang.
- Di campus tiap `CONNECT` keluar lewat device berbeda, jadi IP keluar berbeda
  per request.
- Kalau pool gagal hidup, profil `campus-fallback` (egress `direct`) dipakai
  supaya OpenCode tetap jalan.

## Fitur

- **Rotasi otomatis & manual**: `rotate` dari CLI, slash, atau tombol; budget
  rotasi dibatasi supaya tidak membanjiri Cloudflare.
- **Recycle device**: ganti kunci P-256 pada record WARP yang sama
  (`PATCH /reg/{id}`) — jumlah device tetap, prefix `/64` baru langsung diukur.
- **Burn upstream**: balasan free-limit menandai satu upstream cooldown 10 menit
  (`POST /burn` di rotator). Hanya tunnel upstream itu yang ditutup; tunnel lain
  yang sedang mengalir tetap hidup. Tanpa `?addr`, korban diambil dari tunnel
  yang paling baru aktif.
- **Supervisor tahan mati**: `pool-watch.vbs` memeriksa tiap 15 detik dan
  menyalakan lagi `pool-watch.ps1` dalam 10 detik kalau supervisor berhenti,
  tanpa perlu login ulang. Satu slot juga hanya boleh punya satu recycle
  berjalan.
- **Profil per-SSID**: wifi biasa memakai MASQUE/QUIC; `UNDIPConnect` memakai
  HTTP/2 di atas TCP 443.
- **Pin manual + sticky**: pilihan profil dari UI ditulis ke `campus\manual.json`
  (default 4 jam) supaya watcher SSID tidak membalikkannya. Selama config masih
  `http-connect` dan pool sehat, `wifi-mode.ps1` memperpanjang pin sendiri 30
  menit; pin hanya dilepas kalau pool memang bukan jalur trafik lagi.
- **Keepalive 60 detik**: rotator mengecek tiap upstream dengan CONNECT
  sungguhan tiap 60 s, bukan 15 s — 4 device = 5.760 tunnel/hari, bukan 23.040.
  Deteksi tidak berkurang: device mati tetap terlihat dari request user + probe.
- **Recycle hemat, pulih cepat**: `-RecycleAfterMin 240` (4 jam) + `-RecycleMaxPerHour 4`
  + `-BlacklistHoldMin 20`. Recycle 30 menit membuat 168 putaran/hari dan ~50%
  di antaranya dipicu prefix yang sama; hold 20 menit memutus roulette itu.
  Cooldown free-limit (`/burn`) tetap di-recycle **segera** (di luar jatah), dan
  saat kapasitas tinggal <=1 upstream jatah 4/jam dilewati supaya slot pulih
  jadi cadangan. Kalau proxy enroll mati, `recycle.ps1` langsung pindah ke
  koneksi langsung.
- **Alarm `healthy=0`**: rotator mati, 0 device hidup, atau tidak ada upstream
  tersedia lebih dari `-AlertAfterSec 90` -> `campus\ALERT.txt`,
  `logs\alerts.log`, popup Windows (maks 1x/15 menit), dan snapshot
  `diagnosa.ps1`. File dihapus otomatis saat pool pulih. Uji dengan
  `-TestAlert`, matikan dengan `-NoAlert`.
- **Kontrol dari OpenCode**: `/ngalir`, `/ngalir-stats`, `/rotate`, `/recycle`,
  `/auto` (alias lama `/unlimited`, `/unlimited-stats`, `/ustats` tetap jalan).

## Struktur

```text
setup.ps1                installer: binary, plugin, overlay, daemon, autostart
setup.cmd                pembungkus klik-dua-kali
bin/unlimitedcode.exe    binary siap pakai (dipakai setup.ps1)
plugin/
  unlimitedcode.ts       server plugin: retry bridge + pemicu rotasi
  tui.tsx                TUI: menu kontrol, stats, dialog detail
  gui-experimental.js    Desktop: stats + pill status egress
campus/
  wifi-mode.ps1          reconcile SSID -> profil (satu-satunya otoritas)
  wifi-mode.cmd          watcher background (15 s)
  pool-watch.ps1         penjaga pool: heal rotator/usque, recycle slot, fallback
  pool-watch.vbs         guard tanpa jendela: loop 15 s + kunci tunggal
  pool-on.ps1            nyalakan usque --http2 + rotator 8899
  pool-off.ps1           matikan pool, kembali ke profil home
  recycle.ps1            enroll kunci P-256 baru tanpa menambah device
  rotator.js             HTTP CONNECT round-robin -> SOCKS5 usque
  pool-status.ps1        status pool untuk UI/plugin
  diagnosa.ps1           diagnosa read-only
  CEK-KAMPUS.cmd         menu manual
  profiles/*.json        profil home / campus / campus-fallback
  tools/genkey.js        generator kunci P-256 (SEC1 + SPKI)
cmd/ internal/           daemon, proxy CONNECT, control API, MASQUE, rotasi
```

## Overlay kampus

`setup.ps1` sudah menyalin overlay dan mengunduh `usque.exe`. Sisanya berjalan
sendiri: `pool-on.ps1` mendaftarkan device WARP baru bila `campus\warp\warp-N.json`
belum ada, lalu menjalankan 4 instance `usque socks --http2` di port `11001..11004`
dengan rotator di `8899`.

Syarat tambahan di kampus: Node.js (dipakai `rotator.js`) dan DC / akun WARP yang
bisa registrasi. Di rumah tidak ada syarat tambahan.

Detail perilaku, syarat jaringan, dan rollback ada di
[`campus/README.md`](campus/README.md). Runtime membuat `campus\warp\burnt.json`,
`campus\warp\prefixes.json`, `campus\logs\`, dan `campus\manual.json`; semuanya
tidak masuk repo. Kredensial WARP, token control, dan log juga tidak pernah
di-commit (lihat `.gitignore`).

## Build dari source (opsional)

Butuh Go 1.25+.

```sh
go build -trimpath -ldflags "-s -w -X main.version=0.3.6" -o bin/unlimitedcode.exe ./cmd/unlimitedcode
powershell -ExecutionPolicy Bypass -File .\setup.ps1 -From source
```

Atau langsung: `./bin/unlimitedcode.exe install` (binary, plugin, dan env proxy),
lalu `powershell -File .\setup.ps1 -From source` untuk overlay + daemon.

## Lisensi

MIT - lihat `LICENSE`. Dibuat oleh [@robims](https://github.com/robims).

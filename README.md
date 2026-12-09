# NGALIR

**By @robims**

Satu tujuan: **bikin OpenCode terus mengalir**. Limit per-IP, balasan `429`, dan
jaringan kampus yang memblokir QUIC bukan lagi tembok — NGALIR memutar alamat
keluar dan memilih transport yang lolos, otomatis, tanpa mengubah cara pakai
OpenCode.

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
- **Profil per-SSID**: wifi biasa memakai MASQUE/QUIC; `UNDIPConnect` memakai
  HTTP/2 di atas TCP 443.
- **Pin manual 30 menit**: pilihan profil dari UI ditulis ke `campus\manual.json`
  supaya watcher SSID tidak membalikkannya; habis 30 menit kembali otomatis.
- **Kontrol dari OpenCode**: `/ngalir`, `/ngalir-stats`, `/rotate`, `/recycle`,
  `/auto` (alias lama `/unlimited`, `/unlimited-stats`, `/ustats` tetap jalan).

## Struktur

```text
plugin/
  unlimitedcode.ts       server plugin: retry bridge + pemicu rotasi
  tui.tsx                TUI: menu kontrol, stats, dialog detail
  gui-experimental.js    Desktop: stats + pill status egress
campus/
  wifi-mode.ps1          reconcile SSID -> profil (satu-satunya otoritas)
  wifi-mode.cmd          watcher background (15 s)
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

## Build & install

Butuh Go 1.25+.

```sh
go build -trimpath -ldflags "-s -w -X main.version=0.3.6" -o unlimitedcode.exe ./cmd/unlimitedcode
./unlimitedcode.exe install
```

`install` menyalin plugin ke `~/.config/opencode/plugins/unlimitedcode/`
(`server.ts`, `tui.tsx`, `gui-experimental.js`) dan menyiapkan env proxy OpenCode.
Restart OpenCode setelah install.

## Overlay kampus

1. Salin isi `campus/` ke `%LOCALAPPDATA%\UnlimitedCode\campus\`.
2. Sediakan `campus\tools\usque.exe` (klien usque, tidak disertakan) dan
   `campus\warp\warp-N.json` (kredensial device WARP, tidak disertakan).
3. Jalankan `campus\wifi-mode.cmd` (atau pasang shortcut-nya di Startup).
4. Buka `/ngalir` di OpenCode untuk kontrol manual.

Detail perilaku, syarat jaringan, dan rollback ada di
[`campus/README.md`](campus/README.md). Runtime membuat `campus\warp\burnt.json`,
`campus\warp\prefixes.json`, `campus\logs\`, dan `campus\manual.json`; semuanya
tidak masuk repo. Kredensial WARP, token control, dan log juga tidak pernah
di-commit (lihat `.gitignore`).

## Lisensi

MIT - lihat `LICENSE`. Dibuat oleh [@robims](https://github.com/robims).

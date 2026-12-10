# NGALIR di wifi kampus

Dua profil, satu pengatur: **SSID yang menentukan transport**.

| Jaringan | Profil | Transport | Rotasi IP |
| --- | --- | --- | --- |
| wifi biasa (rumah/hotspot) | `profiles\home.json` | **default repo**: MASQUE in-process, QUIC/HTTP3, `pool_size 2`, `rotate ON` | `0ms` IPv6 `/64` pool + `/rotate` |
| SSID kampus (`UNDIPConnect`) | `profiles\campus.json` | **HTTP/2 di atas TCP 443**: `usque socks --http2` (4 device) -> `rotator.js` -> daemon `http-connect` | round-robin per CONNECT, IPv6 unik per device |
| kampus, pool gagal start | `profiles\campus-fallback.json` | `direct` | tidak ada (sementara, sampai pool hidup lagi) |

Folder ini disalin otomatis oleh `setup.ps1` di root repo (langkah 3).

Kontrak runtime yang dipakai:

- config JSON dengan field `listen/control/allow/allow_ports/egress/rotate/limits`,
  ditulis UTF-8 **tanpa BOM** (parser Go menolak BOM);
- state dir `%LOCALAPPDATA%\UnlimitedCode` (`config.json`, `control.token`,
  `installed_at`, `masque\slot-N.json`, `logs\unlimitedcode.log`);
- plugin bundle `~/.config/opencode/plugins/unlimitedcode/{server.ts,tui.tsx,gui-experimental.js}`
  (nama file persis seperti `plugin/plugin.go`);
- default `config.example.json` dipakai apa adanya untuk profil home.

## Struktur install

```text
%LOCALAPPDATA%\UnlimitedCode\
  unlimitedcode.exe            0.3.6 (binary resmi, tidak di-patch)
  config.json                  profil aktif (selalu ditulis dari campus\profiles\*.json)
  control.token                token control API 127.0.0.1:42988
  masque\slot-0.json           slot MASQUE in-process (endpoint_v6 utuh, IPv6-first)
  masque\slot-1.json
  logs\unlimitedcode.log       log daemon
  campus\                      overlay lokal untuk jaringan kampus
    profiles\home.json         = config.example.json repo
    profiles\campus.json       = http-connect -> rotator 8899
    profiles\campus-fallback.json
    wifi-mode.ps1              SATU-SATUNYA pengatur: baca SSID -> terapkan profil -> verifikasi
    wifi-mode.cmd              watcher background (interval 15 s)
    pool-watch.ps1             penjaga pool: heal rotator/usque, recycle slot, fallback
    pool-watch.vbs             guard tanpa jendela: loop 15 s + kunci tunggal
    pool-on.ps1                nyalakan usque --http2 + rotator (tulis profil campus)
    pool-off.ps1               matikan pool, kembalikan profil home
    CEK-KAMPUS.cmd             menu manual
    rotator.js                 HTTP CONNECT round-robin -> SOCKS5 usque
    recycle.ps1                putar alamat satu device tanpa daftar device baru (PATCH /reg/{id})
    pool-status.ps1/.json      status pool untuk UI/plugin
    diagnosa.ps1               diagnosa read-only (SSID, drift, daemon, pool, jalur nyata)
    tools\usque.exe            klien MASQUE (HTTP/2 & QUIC) - diunduh setup.ps1
    tools\genkey.js            pembuat kunci P-256 untuk enroll MASQUE
    warp\warp-N.json           kredensial device WARP (jangan dihapus)
    warp\burnt.json            blacklist prefix /64 (kedaluwarsa 00:01 UTC)
    warp\prefixes.json         prefix terakhir tiap device (cek bentrok antar device)
    logs\                      wifi-mode.log, pool-on.last.out, usque-N.err, rotator.log
    legacy\                    script lama (campus-on/off, direct-mode, v4-watch) - tidak dipakai
```

Autostart: `%APPDATA%\Microsoft\Windows\Start Menu\Programs\Startup\NGALIR-WiFi.cmd`
dan `NGALIR-PoolWatch.cmd` (dibuat `setup.ps1`) menjalankan watcher saat logon
(user-level, tanpa admin).

## Aturan yang diterapkan

`campus\wifi-mode.ps1` tiap 15 detik:

1. baca SSID aktif (`netsh wlan show interfaces`, fallback `Get-NetConnectionProfile`);
2. tentukan profil: SSID cocok `UNDIPConnect` -> `campus`, selain itu -> `home`;
3. **bandingkan state sebenarnya dengan profil**, bukan cuma "SSID berubah":
   - `config.json` dinormalisasi lalu dibandingkan field-per-field dengan profil;
     kalau beda -> backup `campus\backup-egress-<stamp>\config.json`, tulis profil,
     restart daemon (mempertahankan `--parent-pid` opencode);
   - profil kampus: rotator 8899 harus listen **dan** semua `usque socks` harus
     `--http2`; kalau tidak -> `pool-on.ps1 -Http2 -Devices 4`;
   - profil home: semua proses usque/rotator dimatikan (footprint = default repo);
4. verifikasi: `/health`, `/status` (`egress.mode`), `models.opencode.ai` lewat
   proxy `127.0.0.1:42987` (harus `200`), dan untuk kampus exit IP lewat
   `www.cloudflare.com/cdn-cgi/trace` (harus IPv6, `warp=on`);
5. tulis ringkasan ke `campus\logs\wifi-mode.log` + `wifi-mode.state.json`.

Kalau pool kampus gagal start, switcher menulis `campus-fallback` (egress direct)
supaya opencode tidak menggantung di rotator yang mati, lalu mencoba pool lagi
setiap `PoolRetrySec` (default 180 s).

## Penjaga pool: `pool-watch.ps1`

`wifi-mode.ps1` hanya bertindak saat SSID berubah. Kalau rotator/usque mati di
tengah sesi (pool-on kena timeout, recycle, device drop), daemon masih menunjuk
`http-connect -> 127.0.0.1:8899` yang sudah tertutup, dan OpenCode menampilkan:

```
ERR_PROXY_TUNNEL: Proxy refused to open a tunnel: 502 Bad Gateway
```

`pool-watch.ps1` (interval 5 s, hanya aktif kalau profilnya kampus) menutup
celah itu:

1. rotator 8899 mati, device masih hidup -> rotator dinyalakan ulang (1-2 s);
2. semua device mati -> `pool-on.ps1 -Http2 -NoRestart -Quick`;
3. satu device mati -> start ulang device itu dengan kunci lama;
3b. port hidup tapi tidak ada egress (probe tiap `-ProbeEverySec`, 2x gagal) ->
   start ulang kunci lama; kalau `usque-N.err` memuat `different public key`,
   `usque enroll` dijalankan lebih dulu (endpoint_pub_key basi) — **langsung
   tanpa proxy**, proxy device lain hanya cadangan kalau jalur langsung
   diblokir — beri jeda 700 ms supaya config baru terbaca, baru device
   dinyalakan;
4. device tetap mati setelah 2 percobaan -> `recycle.ps1 -Slot N`: kunci baru
   di-enroll (kalau perlu `enroll -r` untuk regenerasi kunci), IP baru masuk ke
   slot yang sama (jumlah device tetap 4);
5. pool mati lebih dari `-FallbackAfterSec` (75 s) -> `campus-fallback` supaya
   tidak ada 502, balik ke `campus` setelah pool sehat `-RecoverAfterSec` (20 s);
6. tiap `-RecycleAfterMin` menit (default 240 = 4 jam, `0` = mati) satu slot
   yang **tidak sedang dipakai tunnel** di-recycle, jadi alamat keluar berganti
   sendiri dan tidak pernah habis di 4 IP awal. Batas global
   `-RecycleMaxPerHour 4` mencegah puluhan recycle/jam saat prefix terbakar
   berulang; slot yang dapat prefix burnt lagi ditahan `-BlacklistHoldMin 20`
   menit (dipakai dulu) supaya tidak berputar-putar. Pengecualian: kalau
   kapasitas pool tinggal <=1 upstream, jatah 4/jam dilewati supaya slot bisa
   pulih jadi cadangan; jatah berlaku lagi begitu kapasitas >1;
7. `healthy=0` (rotator mati / 0 device hidup / tidak ada upstream tersedia)
   lebih lama dari `-AlertAfterSec` (90 s) -> alarm: `campus\ALERT.txt` (dibaca
   manusia), riwayat di `logs\alerts.log`, popup Windows maksimal 1x/15 menit,
   dan snapshot `logs\alert-snapshot-*.txt` dari `diagnosa.ps1`. `ALERT.txt`
   dihapus sendiri begitu pool sehat lagi (dan baris "pool pulih" masuk log).
   Popup dibatasi supaya tidak jadi spam; riwayat tetap lengkap di `alerts.log`.
   Alarm hanya aktif untuk profil kampus — di profil home pool memang bukan
   jalur trafik, jadi tidak ada yang perlu di alarmkan.

Keepalive rotator sekarang 60 detik (dulu 15): tiap upstream dicek dengan
CONNECT sungguhan ke `cloudflare.com`, jadi 4 device = 5.760 tunnel/hari, bukan
23.040, tanpa kehilangan deteksi — device mati tetap terlihat dari request user
dan probe egress 30 detik. Nilainya diatur `-KeepaliveSec` (pool-watch/pool-on)
dan diteruskan ke `rotator.js` sebagai `--keepalive`.

Kasus nyata 10 Des 2026: Cloudflare memutar kunci endpoint MASQUE dan keempat
device langsung gagal dengan `different public key` (port tetap listen, jadi
tampak hidup). Perbaikan lama meng-enroll lewat proxy device lain — dan karena
semua device kena, proxy itu juga mati, enroll gagal, device berputar tanpa
egress. Sekarang enroll dicoba **langsung** dulu (2 detik per slot, tanpa
proxy), proxy hanya cadangan. Sesudah enroll ulang keempat slot keluar lagi
dengan prefix baru (`2a09:bac1:34a0:38`, `2a09:bac5:3a31:137d`,
`2a09:bac1:34e0:38`, `2a09:bac5:3a32:137d`, colo SIN).

Rotator juga tidak lagi menahan cooldown saat semua upstream gagal: cooldown
dibersihkan sekali (maks tiap 5 s) sebelum menjawab 503, jadi device yang baru
hidup langsung dipakai lagi.

```powershell
powershell -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\UnlimitedCode\campus\pool-watch.ps1"
powershell ... -File pool-watch.ps1 -Once                  # satu putaran, untuk uji
powershell ... -File pool-watch.ps1 -RecycleAfterMin 0     # tanpa recycle otomatis
powershell ... -File pool-watch.ps1 -NoFallback            # jangan pernah pakai direct
powershell ... -File pool-watch.ps1 -TestAlert             # uji ALERT.txt + popup + snapshot
powershell ... -File pool-watch.ps1 -NoAlert               # alarm dimatikan
```

`-TestAlert` hanya menulis alarm contoh lalu keluar: aman dijalankan saat
supervisor aktif (mutex dilewati untuk mode ini). Saat pool sehat, supervisor
menghapus `ALERT.txt` sisa uji pada putaran berikutnya; kalau supervisor sedang
mati, hapus manual sebelum ditinggal.

Satu slot hanya boleh punya satu `recycle.ps1` berjalan: kalau jalur burn dan
jalur "device rusak" meminta slot yang sama, permintaan kedua digabung ke yang
sedang jalan (dua enroll bersamaan saling menimpa `warp-N.json`). Job burn yang
menunggu tidak dihitung timeout selama `recycle.ps1` slot itu masih hidup; batas
totalnya 15 menit supaya job yang benar-benar macet tetap berakhir.

Cooldown free-limit (`/burn`) bukan timer: rotator mengantrekan job, dan pada
putaran berikutnya (<=5 s) slot korban langsung di-recycle - satu job per
putaran, **di luar** jatah `-RecycleMaxPerHour`. Kalau `recycle.ps1` tidak bisa
enroll lewat proxy (port 8899 hidup tapi tidak punya upstream yang keluar, mis.
3 device mati dan satu-satunya device kena limit), enroll diulang **langsung
tanpa proxy**. Kalau jatah 4/jam sudah habis sedangkan kapasitas tinggal <=1
upstream, jatah dilewati supaya slot itu tetap lahir sebagai cadangan; jatah
kembali normal begitu kapasitas >1. Pengaman churn tetap berlaku: satu slot satu
recycle, `burnGuardSec` 180 s, dan `-BlacklistHoldMin 20` menit.

Saat mulai, `pool-watch.ps1` membandingkan `id` di semua `warp\warp-N.json`.
Dua slot dengan `id` sama berarti satu record WARP dipakai dua device: enroll
dan `PATCH /reg` slot kedua akan dijawab `401 Not authorized`, lalu recycle
berputar tanpa henti. Peringatannya masuk `logs\pool-watch.log` sebelum kerusakan
terjadi, jadi id bisa dipulihkan dari `warp-N.json.bak-*` lebih dulu.

`pool-watch.vbs` bukan cuma launcher: dia memeriksa tiap 15 detik dan
menyalakan lagi `pool-watch.ps1` dalam 10 detik kalau supervisor itu berhenti
(crash, dibunuh, atau belum jalan sesudah logon). Karena itu autostart
`NGALIR-PoolWatch.cmd` cukup menjalankan VBS-nya; supervisor tidak bisa mati
diam sampai logon berikutnya. Jeda 60 detik sebelumnya berarti pool bisa
dibiarkan tanpa penjaga selama satu menit penuh setiap kali supervisor mati.

Guard-nya sendiri juga dijaga: `pool-watch.vbs` mengambil kunci file
`logs\pool-watch.vbs.lock` dan keluar kalau kunci sudah dipegang guard lain.
Tanpa itu, autostart + `setup.ps1` + klik manual bisa meninggalkan beberapa
`wscript.exe` yang semuanya berputar tiap 15 detik (pernah menumpuk 8 proses).
`pool-watch.ps1` tetap punya mutex sendiri, jadi dua supervisor tidak akan
pernah berebut config walaupun ada dua guard.

Log: `campus\logs\pool-watch.log` (aksi heal + status tiap 60 s).

## Alur cepat

```powershell
# switcher otomatis (yang dipakai autostart)
powershell -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\UnlimitedCode\campus\wifi-mode.ps1"

# paksa satu kali, tanpa menunggu SSID berubah (untuk uji)
powershell -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\UnlimitedCode\campus\wifi-mode.ps1" -Once
powershell -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\UnlimitedCode\campus\wifi-mode.ps1" -Mode campus -Once
powershell -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\UnlimitedCode\campus\wifi-mode.ps1" -Mode home -Once

# manual: nyalakan / matikan profil kampus
powershell -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\UnlimitedCode\campus\pool-on.ps1" -Http2
powershell -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\UnlimitedCode\campus\pool-off.ps1"

# putar alamat satu device (tanpa daftar device baru; lihat bagian Recycle)
powershell -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\UnlimitedCode\campus\recycle.ps1" -Slot 1

# menu
campus\CEK-KAMPUS.cmd
```

Matikan watcher:

```powershell
Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -match 'wifi-mode\.ps1' } |
  ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
```

## Profil

`profiles\home.json` (persis `config.example.json` repo):

```json
{
  "listen": "127.0.0.1:42987",
  "control": "127.0.0.1:42988",
  "allow": ["opencode.ai", "*.opencode.ai"],
  "allow_ports": [443, 80],
  "egress": { "mode": "masque", "pool_size": 2, "passthrough": true, "direct_fallback": false },
  "rotate": { "enabled": true, "timeout_seconds": 45, "failure_cooldown_seconds": 5, "max_per_hour": 30, "max_per_day": 300 },
  "limits": { "max_tunnels": 128, "idle_timeout_seconds": 300, "dial_timeout_seconds": 10 }
}
```

`profiles\campus.json` (satu-satunya beda: egress + allow trace + rotate mati):

```json
{
  "listen": "127.0.0.1:42987",
  "control": "127.0.0.1:42988",
  "allow": ["opencode.ai", "*.opencode.ai", "www.cloudflare.com"],
  "allow_ports": [443, 80],
  "egress": { "mode": "http-connect", "upstream": "http://127.0.0.1:8899", "passthrough": true, "direct_fallback": false },
  "rotate": { "enabled": false, "timeout_seconds": 45, "failure_cooldown_seconds": 5, "max_per_hour": 0, "max_per_day": 0 },
  "limits": { "max_tunnels": 128, "idle_timeout_seconds": 300, "dial_timeout_seconds": 10 }
}
```

`rotate.enabled=false` di mode `http-connect` memang perilaku daemon (tidak ada slot
MASQUE untuk diputar). Yang memutar IP adalah `rotator.js` per CONNECT; plugin
(`server.ts`) otomatis memakai `POST http://127.0.0.1:8898/rotate` saat daemon
menjawab `{"status":"disabled"}`.

`/rotate` hanya menutup tunnel yang sudah **menganggur** (`--rotate-idle`, default
15 menit; `0` = tidak menutup apa pun). Tunnel yang masih mengalir tidak pernah
diputus, jadi retry OpenCode tidak lagi berubah menjadi `ECONNRESET`; yang membuat
IP berganti adalah CONNECT baru (epoch proxy di-bump) yang mendarat di device WARP
lain lewat LRU.

## Cara kerja

```text
opencode
  -> 127.0.0.1:42987        UnlimitedCode
       |- profil home   -> MASQUE in-process (QUIC/UDP 443, IPv6 2a09:...)
       |- profil campus -> 127.0.0.1:8899  rotator.js (round-robin per CONNECT)
                           -> 11001..11004  usque socks --http2 (MASQUE/HTTP2 di TCP 443)
                           -> WARP egress   IPv6 unik per device
```

Host di luar `allow` dikirim DIRECT tanpa log (IP asli). Karena itu pengukuran exit
IP harus memakai host yang ada di `allow` (`www.cloudflare.com` hanya di profil kampus).

## Recycle slot (tanpa device baru)

Repo tidak selalu mendaftarkan device baru saat rotasi: `internal/masque/client.go`
(`enrollNewKey`) mengganti kunci pada record yang sama lewat `PATCH /reg/{id}`.
`campus\recycle.ps1` memakai jalur itu untuk pool usque - jumlah device tetap 4,
tapi tiap device bisa berganti alamat berkali-kali.

Alur per device (`warp\warp-N.json`):

1. `id`, `access_token`, `private_key` dibaca dari `warp\warp-N.json`;
2. `tools\genkey.js` membuat pasangan kunci P-256 (SEC1 DER + SPKI DER);
3. `PATCH https://api.cloudflareclient.com/v0a4471/reg/{id}` dengan
   `{"key":"<b64 SPKI>","key_type":"secp256r1","tunnel_type":"masque"}` dan
   `Authorization: Bearer <access_token>` - lewat rotator 8899 kalau pool hidup,
   atau SOCKS device usque yang sedang jalan (`socks5h://127.0.0.1:1100N`), atau
   `HTTPS_PROXY`, atau `-Proxy` manual;
4. respons dipakai menulis ulang `warp-N.json` (`private_key`, `endpoint_v4/v6`,
   `endpoint_pub_key`, `ipv4`, `ipv6`; `id` + `access_token` tidak berubah) -
   salinan lama disimpan di `backup-recycle-<stamp>\`;
5. hanya usque device itu yang di-restart (port `1100N`, `--http2`);
6. alamat keluar diukur lewat SOCKS device itu; sukses kalau prefix `/64` beda dari
   sebelumnya, belum ada di blacklist, dan tidak dipakai device lain;
7. prefix lama masuk `warp\burnt.json` (kedaluwarsa `00:01 UTC`, cap 500 - sama
   seperti `markBurnt` di repo); prefix terakhir dicatat di `warp\prefixes.json`.

`key_type` = `secp256r1`, bukan `curve25519`: `curve25519` dipakai saat `POST /reg`
(akun WireGuard baru), sedangkan device MASQUE memegang kunci P-256 (`private_key`
di `warp-N.json` = SEC1 DER P-256, `endpoint_pub_key` = kunci server P-256).
`PATCH /reg` dengan `curve25519` mengganti tipe tunnel dan mematikan MASQUE; kalau
memang perlu dipaksa, parameternya tetap ada: `-KeyType curve25519`.

```powershell
cd "$env:LOCALAPPDATA\UnlimitedCode\campus"
powershell -ExecutionPolicy Bypass -File recycle.ps1 -ListBurnt
powershell -ExecutionPolicy Bypass -File recycle.ps1 -Slot 2 -DryRun
powershell -ExecutionPolicy Bypass -File recycle.ps1 -Slot 2
powershell -ExecutionPolicy Bypass -File recycle.ps1 -All
powershell -ExecutionPolicy Bypass -File recycle.ps1 -Slot 3 -RestartOnly   # tanpa API
```

Catatan:

- Di kampus `api.cloudflareclient.com` diblokir DNS, jadi enroll harus lewat tunnel:
  rotator 8899 (pool hidup) atau SOCKS device usque yang jalan. Tanpa keduanya
  `recycle.ps1` jatuh ke koneksi langsung dan biasanya gagal (`HTTP 000`).
- `429/1015`: percobaan diulang dengan jeda (`-MaxTries`, default 4). Kalau semua
  percobaan kena limit, `warp-N.json` tidak ditulis dan device tetap memakai kunci lama.
- Setelah restart, rotator mencatat 2 kegagalan beruntun untuk upstream itu lalu
  mengistirahatkannya 30 detik; request berikutnya tetap jalan lewat device lain.
- `-RestartOnly` melewati `PATCH /reg` (tanpa API): berguna kalau kuota API habis.
  Kalau alamat keluar tetap di `/64` yang sama, percobaan diulang.
- Kalau device sedang mati (mis. masih di wifi biasa), skrip hanya menulis kredensial
  baru tanpa mengukur alamat keluar. Pakai `-StartDevice` untuk menjalankan device itu
  sebentar; `-KeepRunning` membiarkannya hidup setelah selesai.
- Jalankan saat pool stabil: `wifi-mode.ps1` bisa menyalakan ulang seluruh pool kalau
  mendeteksi pool kampus tidak sehat, dan itu mematikan device yang sedang direcycle.
- Rollback satu device: salin balik `backup-recycle-<stamp>\warp-N.json`, lalu
  restart device itu (atau `pool-on.ps1` untuk seluruh pool).

## Kenapa `--http2` di kampus

Pola yang terukur di UNDIPConnect: handshake QUIC ke `162.159.198.2:443` lolos, tapi
data di dalam tunnel mati (`context deadline exceeded`, proxy `code=000`). `usque socks
--http2` memakai HTTP/2 di atas TCP+TLS 443, jadi tidak bergantung pada UDP:

```text
2026/12/09 11:56:04 Using HTTP/2 endpoint 162.159.198.2:443
2026/12/09 11:56:04 Connected to MASQUE server
trace : ip=2a09:bac5:3a30:15f::23:488 warp=on
code/t: 200 1.910649s
```

Di wifi biasa, QUIC/HTTP3 tetap dipakai (default repo) karena lebih cepat dan tetap
memberi egress IPv6 unik per device saat pool kampus aktif.

### SNI wajib untuk `--http2`

Default `--http2` memakai SNI `cloudflareaccess.com`. Per 10 Des 2026 edge Cloudflare
menyajikan sertifikat dengan kunci publik berbeda untuk SNI itu, sehingga pin
`endpoint_pub_key` ditolak:

```text
x509: no valid chains built: remote endpoint has a different public key than what we trust in config.json
```

Karena itu semua peluncuran usque (`pool-on.ps1`, `pool-watch.ps1`, `recycle.ps1`)
menambahkan `-s consumer-masque.cloudflareclient.com`; SNI tersebut masih memakai
kunci yang di-pin dan tunnel tersambung normal. Kalau Cloudflare memutar kunci lagi,
perbarui `endpoint_pub_key` di `warp\warp-N.json` (atau `usque enroll`), jangan hapus
pin-nya.

## Bukti pengukuran

| Hal | Status | Bukti |
| --- | --- | --- |
| profil home = default repo | terbukti (9 Des 18:07) | `/status` `egress=masque`, `hop.enabled=true`, `pool.active_ip=2a09:bac5:3a35:15f::23:486`, models `200` x3 |
| SSID kampus -> http2 | terbukti (9 Des 18:21) | `/status` `egress=http-connect -> http://127.0.0.1:8899`, models `200` x4, 3 exit IP IPv6 unik `warp=on` |
| balik ke home -> pool mati | terbukti (9 Des 18:21) | `config drift -> home`, daemon restart, `pool dihentikan (5 proses)`, models `200` |
| `usque socks` pilih IPv6 | terbukti | 4 device -> 4 IPv6 unik `2a09:...` lewat rotator |
| `usque --http2` di kampus | terbukti | `Connected to MASQUE server`, `www.cloudflare.com/cdn-cgi/trace` -> `ip=2a09:... warp=on` |
| UDP 443 diblokir UNDIPConnect | terbukti | QUIC mati (`SOCKS client closed during negotiation`), `--http2` hidup 0.17 s |

Mode usque lain tidak dipakai: `l4-http-proxy`/`l4-socks` memilih IPv4 dan IPv4 WARP
gratis dipakai bersama (`104.28.x`), jadi rotasi tidak mengganti IP.

## `/rotate` di opencode

`POST http://127.0.0.1:42988/rotate` menjawab `{"status":"disabled"}` saat `egress.mode
= http-connect`. Plugin (`~/.config/opencode/plugins/unlimitedcode/server.ts`) memakai
rotator sebagai fallback:

```powershell
curl.exe -s -X POST http://127.0.0.1:8898/rotate      # {"status":"ok","closed":0,"kept":1,"pending":0,"idle_ms":900000}
curl.exe -s -X POST "http://127.0.0.1:8898/rotate?hard=1"   # tutup semua tunnel
```

`closed` = tunnel yang ditutup, `kept` = tunnel aktif yang dipertahankan, `pending` =
CONNECT yang masih handshake (tidak disentuh).

Alamat kontrol rotator ada di `campus\pool-status.json` (`"control": 8898`), ditulis
ulang tiap 5 detik; plugin mengabaikannya kalau lebih tua dari 30 detik. Plugin dibaca
opencode saat start, jadi restart opencode sekali setelah file plugin berubah.

Tombol egress di TUI (`m`/`h`) juga mengikuti struktur ini: `doSwitchEgress` sekarang
menulis `campus\profiles\home.json` / `campus\profiles\campus.json` (fallback ke bentuk
lama hanya kalau file profil tidak ada), bukan lagi `{"egress":{"mode":"masque"}}` yang
membuang `pool_size`, `passthrough`, dan `rotate` default repo.

## UI plugin (TUI)

Menu `NGALIR Controls` (`/ngalir`, alias lama `/unlimited`, atau klik `NGALIR` di
footer prompt) sengaja pendek dan hanya memuat mode yang aktif - tidak ada campuran
data home dan campus. Semua baris bisa diklik; `Details` membuka dialog info lengkap
mode itu.

| Mode home (wifi biasa) | Mode campus (`UNDIPConnect`) |
| --- | --- |
| `Details` - `pool 2/2 · rot 453` | `Details` - `4/4 up · burnt 5` |
| `Rotate IP` - `<IPv6 aktif>` | `Rotate IP` - `tutup tunnel · IP baru` |
| `Switch to HTTPS` - `profil campus · usque` | `Recycle device N` - `<prefix /64>` |
| `Restart daemon` | `Switch to MASQUE` - `profil home · QUIC` |
| `Stats` | `Restart daemon`, `Stats` |

`Details` menampilkan profil + SSID + umur poll, lalu:
- home: `Egress masque`, `Active IP`, rotations/burnt daemon, tabel slot MASQUE;
- campus: `Devices 4/4 up`, rotator 8899/8898, blacklist + jam reset, tabel
  `warp-N` -> port `1100N` -> state upstream (`ready`/`cooldown`) -> prefix `/64`.

Tombol di dialog detail: `r` rotate, `c` recycle (kampus), `m`/`h` ganti profil,
`a` kembali otomatis, `x` restart daemon.

`Recycle device N` menjalankan `campus\recycle.ps1 -Slot N -StartDevice` (kunci baru,
tanpa device baru), menunggu selesai (20-40 s), lalu menampilkan prefix `/64` barunya -
sama dengan menjalankan skripnya langsung, hanya saja terukur dan terlihat di UI.

### Pin manual (pindah profil dari TUI)

Watcher `wifi-mode.ps1` reconcile tiap 15 detik dan biasanya memaksa profil mengikuti
SSID. Saat tombol `Switch to ...` dipakai, TUI menulis `campus\manual.json`:

```json
{ "profile": "home", "until": 1796820600, "by": "tui", "at": "2026-12-09T19:40:00+07:00" }
```

`until` = Unix detik, TTL default 4 jam (240 menit). Selama pin berlaku,
`wifi-mode.ps1` memakai `profile` pin di atas keputusan SSID. Kalau `until`
lewat sementara `config.json` masih `http-connect` (pool kampus memang jalur
trafik), watcher **memperpanjang sendiri 30 menit** dan menulis `"by": "sticky"`
— pool tidak lagi dibongkar tiap 30 menit hanya karena timer pin habis. Kalau
egress sudah bukan `http-connect`, pin dilepas dan profil kembali mengikuti
SSID seperti dulu. `Back to auto` (baris menu saat pin aktif), tombol `a` di
dialog detail, atau slash `/auto` menghapus pin lalu menjalankan
`wifi-mode.ps1 -Once` supaya profil langsung berubah tanpa menunggu interval.
`diagnosa.ps1` menampilkan pin aktif di bagian 1, jadi snapshot alarm tidak
salah menyimpulkan "seharusnya home".

## Backup & rollback

| Path | Isi |
| --- | --- |
| `campus\profiles\home.json` | default repo; dipulihkan setiap kali kembali ke wifi biasa |
| `campus\config.baseline.json` | salinan `profiles\home.json` yang ditulis `pool-on.ps1` |
| `campus\backup-egress-<stamp>\config.json` | config sebelum switcher mengganti profil |
| `campus\backup-pool-<stamp>\config.json` | config sebelum pool dinyalakan |
| `campus\backup-recycle-<stamp>\warp-N.json` | kredensial device sebelum `recycle.ps1` mengganti kunci |
| `campus\backup-repair-<stamp>\` | config + slot sebelum repair 9 Des 18:06 |
| `campus\legacy\` | script lama (`campus-on/off`, `direct-mode`, `v4-watch`, `normal-snapshot`) |
| `masque_backup\` | salinan slot MASQUE percobaan lama |

Rollback:

```powershell
# cara normal: kembali ke default repo
powershell -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\UnlimitedCode\campus\pool-off.ps1"

# paksa profil home tanpa menyentuh pool
Copy-Item "$env:LOCALAPPDATA\UnlimitedCode\campus\profiles\home.json" `
          "$env:LOCALAPPDATA\UnlimitedCode\config.json" -Force
Get-Process unlimitedcode | Stop-Process -Force   # daemon naik lagi saat opencode request
```

Folder backup tidak pernah dihapus oleh script mana pun.

## Catatan

- **Enroll device butuh internet non-kampus**: `api.cloudflareclient.com` diblokir DNS
  kampus. `pool-on.ps1` melewati langkah ini kalau `warp\warp-N.json` sudah ada.
- **Jangan tulis file dengan BOM UTF-8**; parser Go di UC menolak BOM. Semua script di
  sini memakai `UTF8Encoding($false)`.
- Slot MASQUE harus tetap punya `endpoint_v6` (IPv6-first seperti repo). Script lama
  `v4-watch.ps1` yang mengosongkannya sudah dipindah ke `legacy\` dan tidak dijalankan.
- Setelah reboot/login, watcher (autostart) yang menyamakan `config.json` dengan SSID;
  kalau opencode sudah request sebelum itu, plugin tetap menyalakan daemon dengan
  config terakhir dan switcher membetulkannya dalam <= 15 detik.

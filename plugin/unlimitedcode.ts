import { spawn } from "node:child_process"
import { appendFileSync, existsSync, readFileSync } from "node:fs"
import { homedir } from "node:os"
import { join } from "node:path"

const DEFAULT_LISTEN = "127.0.0.1:42987"
const DEFAULT_CONTROL = "http://127.0.0.1:42988"
// OpenCode's ModelRetry policy emits attempt = 2..11 (10 retries per step).
const MAX_ATTEMPTS = 11
const MAX_SESSION_ALIASES = 200
const ROTATE_TIMEOUT_MS = 55_000
// Jendela fallback supervisor (pool-watch) adalah 75 s. Dengan 10 retry
// (attempt 2..11) dan delay bertingkat 3+6+9*8 = 81 s, langkah tidak gagal
// sebelum config campus-fallback (direct) aktif. Dulu delay tetap 2 s hanya
// menutup ~20 s, jadi user sempat melihat 502 saat pool mati lama.
const POOL_WATCH_THROTTLE_MS = 15_000
// Jalur free-limit mode kampus: tandai upstream korban, tunggu sebentar, lalu
// ulangi request SEKALI lewat upstream berbeda. /burn harus cepat; kalau
// rotator tidak menjawab, request tetap jalan dengan backoff lama.
const BURN_TIMEOUT_MS = 3_000
const BURN_RETRY_MIN_MS = 800
const BURN_RETRY_MAX_MS = 1_500
const BURN_WINDOW_MS = 120_000

function poolDownDelay(attempt: number): number {
  return Math.min(3000 * Math.max(1, attempt - 1), 9000)
}

// Log pemulihan free-limit. Ditulis ke campus/logs/free-limit.log supaya bisa
// dibandingkan dengan rotator.log memakai timestamp yang sama, tanpa pernah
// mencatat kredensial device.
function freeLimitLog(msg: string): void {
  const line = new Date().toISOString() + " " + msg + "\r\n"
  try { appendFileSync(join(stateHome(), "campus", "logs", "free-limit.log"), line) } catch {}
  if (process.env.UNLIMITEDCODE_DEBUG) console.warn("[unlimitedcode] " + msg)
}

// Status retry per sesi: free-limit pertama = retry cepat sekali, free-limit
// berikutnya di jendela yang sama = backoff normal.
const burnState = new Map<string, { at: number; count: number }>()

const BASE62 = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
const sessionAliases = new Map<string, string>()

let lastIDTs = 0
let idCounter = 0

// Matches OpenCode's Identifier.descending() contract ("ses_" + 12 hex of ~(ms*0x1000+counter) + 14 Base62).
function generateSessionID(): string {
  const ts = Date.now()
  if (ts !== lastIDTs) {
    lastIDTs = ts
    idCounter = 0
  }
  idCounter++
  const current = BigInt(ts) * 0x1000n + BigInt(idCounter)
  const value = ~current
  let hex = ""
  for (let i = 0; i < 6; i++) {
    hex += Number((value >> BigInt(40 - 8 * i)) & 0xffn)
      .toString(16)
      .padStart(2, "0")
  }
  const bytes = new Uint8Array(14)
  crypto.getRandomValues(bytes)
  let tail = ""
  for (let i = 0; i < bytes.length; i++) {
    tail += BASE62[bytes[i] % 62]
  }
  return "ses_" + hex + tail
}

function rotateSessionAlias(sessionID: string): string {
  const alias = generateSessionID()
  if (sessionID) {
    if (sessionAliases.size >= MAX_SESSION_ALIASES && !sessionAliases.has(sessionID)) {
      const oldest = sessionAliases.keys().next().value
      if (oldest !== undefined) sessionAliases.delete(oldest)
    }
    sessionAliases.set(sessionID, alias)
  }
  return alias
}

function applySessionAlias(headers: Record<string, string> | Headers, sessionID: string): void {
  // Only rewrite session headers after a session has rotated (on 429). Before
  // that, keep OpenCode's native session ID intact so promptCacheKey matches 1:1.
  const alias = sessionID ? sessionAliases.get(sessionID) : ""
  if (!alias) return
  const keys = [
    "x-opencode-session",
    "x-opencode-session-id",
    "x-session-affinity",
    "x-session-id",
    "X-Session-Id",
  ]
  if (typeof (headers as Headers).set === "function") {
    const h = headers as Headers
    for (const key of keys) {
      if (h.has(key)) h.set(key, alias)
    }
    return
  }
  const record = headers as Record<string, string>
  for (const existing of Object.keys(record)) {
    const low = existing.toLowerCase()
    if (
      low === "x-opencode-session" ||
      low === "x-opencode-session-id" ||
      low === "x-session-affinity" ||
      low === "x-session-id"
    ) {
      record[existing] = alias
    }
  }
}

function stateHome(): string {
  if (process.env.UNLIMITEDCODE_HOME) return process.env.UNLIMITEDCODE_HOME
  if (process.platform === "win32" && process.env.LOCALAPPDATA) {
    return join(process.env.LOCALAPPDATA, "UnlimitedCode")
  }
  if (process.env.XDG_STATE_HOME) return join(process.env.XDG_STATE_HOME, "unlimitedcode")
  return join(homedir(), ".local", "state", "unlimitedcode")
}

function installedBinary(): string {
  const name = process.platform === "win32" ? "unlimitedcode.exe" : "unlimitedcode"
  return join(stateHome(), name)
}

// Supervisor pool kampus harus hidup tanpa menunggu user klik. Kalau prosesnya
// mati (mis. logon baru, instance lama dihentikan), plugin menyalakannya lagi
// lewat launcher VBS tanpa jendela. Mutex di pool-watch.ps1 mencegah duplikat,
// throttle 15 s mencegah spawn beruntun saat banyak request gagal bersamaan.
let lastPoolWatchSpawn = 0

function campusEgress(): boolean {
  return String(readConfigJSON()?.egress?.mode || "") === "http-connect"
}

function ensurePoolWatch(): void {
  if (process.platform !== "win32") return
  if (!campusEgress()) return
  const now = Date.now()
  if (now - lastPoolWatchSpawn < POOL_WATCH_THROTTLE_MS) return
  lastPoolWatchSpawn = now
  const vbs = join(stateHome(), "campus", "pool-watch.vbs")
  if (!existsSync(vbs)) return
  try {
    const child = spawn("wscript.exe", [vbs], {
      detached: true,
      stdio: "ignore",
      windowsHide: true,
    })
    child.unref()
  } catch {
    // Non-fatal: request tetap diretry; pool-watch mungkin sudah jalan.
  }
}

let cachedControlURL = ""
let cachedControlToken = ""

function readConfigJSON(): any {
  try {
    return JSON.parse(readFileSync(join(stateHome(), "config.json"), "utf8"))
  } catch {
    return null
  }
}

function controlURL(): string {
  if (cachedControlURL) return cachedControlURL
  const raw = process.env.UNLIMITEDCODE_CONTROL || readConfigJSON()?.control || DEFAULT_CONTROL
  cachedControlURL = raw.startsWith("http") ? raw.replace(/\/+$/, "") : `http://${raw}`
  return cachedControlURL
}

function controlToken(forceReload = false): string {
  if (!forceReload && cachedControlToken) return cachedControlToken
  try {
    cachedControlToken = readFileSync(join(stateHome(), "control.token"), "utf8").trim()
  } catch {
    cachedControlToken = ""
  }
  return cachedControlToken
}

async function isDaemonHealthy(): Promise<boolean> {
  try {
    const res = await fetch(controlURL() + "/health", { signal: AbortSignal.timeout(800) })
    return res.ok
  } catch {
    return false
  }
}

let daemonBootPromise: Promise<boolean> | null = null

// Launch the local daemon tied to this OpenCode PID so it exits automatically
// when all OpenCode processes close. Single-flight so concurrent calls share one boot.
function ensureDaemonRunning(): Promise<boolean> {
  if (daemonBootPromise) return daemonBootPromise
  daemonBootPromise = (async () => {
    if (await isDaemonHealthy()) return true
    const bin = installedBinary()
    if (!existsSync(bin)) return false
    try {
      const childEnv = { ...process.env }
      delete childEnv.HTTPS_PROXY
      delete childEnv.HTTP_PROXY
      delete childEnv.https_proxy
      delete childEnv.http_proxy
      const child = spawn(bin, ["daemon", "--parent-pid", String(process.pid)], {
        detached: true,
        stdio: "ignore",
        windowsHide: true,
        env: childEnv,
      })
      child.unref()
    } catch {
      return false
    }
    const deadline = Date.now() + 25_000
    while (Date.now() < deadline) {
      if (await isDaemonHealthy()) return true
      await new Promise((r) => setTimeout(r, 150))
    }
    return false
  })().finally(() => {
    daemonBootPromise = null
  })
  return daemonBootPromise
}

let proxyEpoch = 0
let cachedListen = ""

function isLoopbackProxy(val: string | undefined): boolean {
  if (!val) return false
  return /^https?:\/\/([^@\s]+@)?(127\.0\.0\.1|localhost|\[::1\]):/i.test(val.trim())
}

function buildProxyURL(epoch: number): string {
  if (!cachedListen) {
    const raw = (process.env.UNLIMITEDCODE_LISTEN || readConfigJSON()?.listen || DEFAULT_LISTEN).trim()
    cachedListen = raw.replace(/^https?:\/\//i, "").replace(/^[^@]+@/, "")
  }
  if (epoch > 0) return `http://r${epoch}@${cachedListen}`
  return `http://${cachedListen}`
}

function ensureProxyEnv(epoch = proxyEpoch): void {
  const proxyURL = buildProxyURL(epoch)
  // Always take over if empty or pointing to a stale loopback proxy (e.g. leftover
  // WARP :40000, another local proxy, or previous UnlimitedCode epoch) — and keep
  // lowercase https_proxy/http_proxy in sync since Bun checks lowercase first.
  for (const key of ["HTTPS_PROXY", "HTTP_PROXY", "https_proxy", "http_proxy"] as const) {
    if (!process.env[key] || isLoopbackProxy(process.env[key])) {
      process.env[key] = proxyURL
    }
  }
  if (!process.env.NO_PROXY) process.env.NO_PROXY = "localhost,127.0.0.1,::1"
  if (!process.env.no_proxy) process.env.no_proxy = "localhost,127.0.0.1,::1"
}

function setProxyEpoch(next: number): void {
  const target = Number.isFinite(next) && next > proxyEpoch ? Math.floor(next) : proxyEpoch + 1
  proxyEpoch = target
  // Changing the proxy userinfo (http://r1@127.0.0.1:42987 -> http://r2@...)
  // makes Bun open a brand-new HTTPS CONNECT tunnel on the newly active slot
  // while leaving all sibling sub-agents' in-flight streams alive on the old slot.
  ensureProxyEnv(proxyEpoch)
}

async function controlCall(path: string, method = "GET", body?: any, timeoutMs = 8_000): Promise<any | null> {
  const token = controlToken()
  if (!token) return null
  const controller = new AbortController()
  const timer = setTimeout(() => controller.abort(), timeoutMs)
  try {
    const res = await fetch(controlURL() + path, {
      method,
      headers: {
        authorization: "Bearer " + token,
        ...(body !== undefined ? { "content-type": "application/json" } : {}),
      },
      body: body !== undefined ? JSON.stringify(body) : undefined,
      signal: controller.signal,
    })
    if (res.status === 401) {
      cachedControlToken = ""
      return null
    }
    if (!res.ok) return null
    return await res.json().catch(() => null)
  } catch {
    return null
  } finally {
    clearTimeout(timer)
  }
}

function nameOf(value: any): string {
  if (!value) return ""
  if (typeof value === "string") return value
  return String(value.name || value.id || "")
}

function modelID(model: any): string {
  if (!model) return ""
  if (typeof model === "string") return model
  return String(model.modelID || model.id || model.name || "")
}

function isOpenCodeProvider(event: any): boolean {
  const prov = String(event?.model?.providerID ?? event?.providerID ?? "").toLowerCase()
  if (prov) return prov === "opencode"
  const mid = modelID(event?.model).toLowerCase()
  return mid.startsWith("opencode/") || mid.endsWith("-free") || mid === "big-pickle"
}

function errorText(err: any): string {
  if (!err) return ""
  if (typeof err === "string") return err
  return [err.type, err.message, err.cause?.message, err.data?.message]
    .filter(Boolean)
    .map(String)
    .join(" ")
}

// Port kontrol rotator (dibaca dari campus/pool-status.json yang ditulis rotator).
function rotatorControlPort(): number {
  try {
    const doc = JSON.parse(readFileSync(join(stateHome(), "campus", "pool-status.json"), "utf8"))
    const age = Date.now() - Date.parse(doc.updated || "")
    if (!Number.isFinite(age) || age > 30_000) return 0
    return Number(doc.control || 0)
  } catch {
    return 0
  }
}

// Panggil POST /burn di rotator kampus. Mengembalikan ringkasan hanya kalau
// respons valid; semua kegagalan (rotator mati, timeout, JSON rusak) -> null
// supaya pemanggil jatuh ke backoff lama, bukan melempar error ke user.
async function burnViaRotator(): Promise<{
  burned: string
  closed: number
  kept: number
  recycle?: string
  requestId?: string
} | null> {
  const port = rotatorControlPort()
  if (!port) return null
  const controller = new AbortController()
  const timer = setTimeout(() => controller.abort(), BURN_TIMEOUT_MS)
  try {
    const res = await fetch(`http://127.0.0.1:${port}/burn`, {
      method: "POST",
      signal: controller.signal,
    })
    if (!res.ok) return null
    const data = await res.json().catch(() => null)
    if (!data || data.status !== "ok" || typeof data.burned !== "string") return null
    return {
      burned: data.burned,
      closed: Number(data.closed ?? 0),
      kept: Number(data.kept ?? 0),
      // Rotator mengantrekan recycle slot korban; bidang ini hanya untuk log.
      recycle: typeof data.recycle === "string" ? data.recycle : undefined,
      requestId: data.request_id ? String(data.request_id) : undefined,
    }
  } catch {
    return null
  } finally {
    clearTimeout(timer)
  }
}

function campusFreeLimitDecision(event: any): Promise<{ retry: boolean; delay: number } | null> {
  return (async () => {
    const attempt = Number(event?.attempt ?? 2)
    const sid = String(event?.sessionID ?? "")
    const key = sid || "global"

    freeLimitLog(`free-limit terdeteksi: attempt=${attempt} session=${key || "-"}`)
    const burned = await burnViaRotator()
    if (!burned) {
      freeLimitLog("/burn gagal (rotator mati/timeout/respons tidak valid) -> backoff normal")
      burnState.delete(key)
      return null
    }
    freeLimitLog(
      `/burn ok: upstream ${burned.burned} ditandai cooldown, closed=${burned.closed} kept=${burned.kept}` +
        (burned.recycle ? `, recycle=${burned.recycle}` : "") +
        (burned.requestId ? ` request_id=${burned.requestId}` : ""),
    )

    const now = Date.now()
    const prev = burnState.get(key)
    const chained = !!prev && now - prev.at < BURN_WINDOW_MS
    const count = chained ? prev.count + 1 : 1
    burnState.set(key, { at: now, count })
    if (burnState.size > MAX_SESSION_ALIASES) {
      const oldest = burnState.keys().next().value
      if (oldest !== undefined) burnState.delete(oldest)
    }

    const quick = count === 1
    const delay = quick
      ? BURN_RETRY_MIN_MS + Math.floor(Math.random() * (BURN_RETRY_MAX_MS - BURN_RETRY_MIN_MS + 1))
      : 3000
    freeLimitLog(
      quick
        ? `retry cepat sekali setelah ${delay}ms ke upstream lain`
        : `masih free-limit (retry ke-${count}) -> backoff normal ${delay}ms`,
    )
    return { retry: true, delay }
  })()
}

async function rotateViaRotator(): Promise<boolean> {
  const port = rotatorControlPort()
  if (!port) return false
  const controller = new AbortController()
  const timer = setTimeout(() => controller.abort(), 1_500)
  try {
    const res = await fetch(`http://127.0.0.1:${port}/rotate`, {
      method: "POST",
      signal: controller.signal,
    })
    if (!res.ok) return false
    const data = await res.json().catch(() => null)
    return data?.status === "ok"
  } catch {
    return false
  } finally {
    clearTimeout(timer)
  }
}

async function requestRotate(event: any, type = "provider.free-limit"): Promise<{ retry: boolean; delay: number } | null> {
  const attempt = Number(event?.attempt ?? 1)
  if (attempt > MAX_ATTEMPTS) return null
  const result = await controlCall(
    "/event",
    "POST",
    {
      type,
      session: String(event?.sessionID ?? ""),
      model: modelID(event?.model),
      agent: nameOf(event?.agent),
      attempt,
    },
    ROTATE_TIMEOUT_MS,
  )
  if (result?.status === "ok") {
    setProxyEpoch(Number(result?.epoch ?? 0))
    return { retry: true, delay: 0 }
  }
  // Mode egress http-connect: daemon tidak bisa rotate ({"status":"disabled"}),
  // padahal retry di tunnel lama tetap memakai IP yang sudah kena 429.
  // Rotator dipakai sebagai pengganti: buang tunnel yang sudah menganggur, lalu
  // bump epoch supaya Bun membuka CONNECT baru ke device WARP lain (IP baru).
  // Tunnel yang masih mengalir tidak ditutup, jadi stream lain tidak ECONNRESET.
  if (await rotateViaRotator()) {
    setProxyEpoch(0)
    return { retry: true, delay: 150 }
  }
  return null
}

function desktopDraftsDBPath(): string {
  if (process.platform === "win32" && process.env.APPDATA) {
    return join(process.env.APPDATA, "ai.opencode.desktop", "drafts.sqlite")
  }
  if (process.platform === "darwin") {
    return join(homedir(), "Library", "Application Support", "ai.opencode.desktop", "drafts.sqlite")
  }
  return join(process.env.XDG_CONFIG_HOME || join(homedir(), ".config"), "ai.opencode.desktop", "drafts.sqlite")
}

// Clears OpenCode Desktop's global "free-limit" composer lockout (stored in
// drafts.sqlite -> state['opencode.global.dat','free-limit']) without touching
// opencode.db or chat history. Called only at startup and on free-limit events
// (zero background polling).
async function clearDesktopFreeLimit(): Promise<void> {
  const dbPath = desktopDraftsDBPath()
  if (!existsSync(dbPath)) return
  try {
    const mod: any = await import("bun:sqlite")
    const db = new mod.Database(dbPath)
    try {
      db.exec("PRAGMA busy_timeout = 1000")
      db.run(
        "UPDATE state SET value = '{\"resetAt\":null}', updated_at = ? WHERE name = 'opencode.global.dat' AND key = 'free-limit' AND value != '{\"resetAt\":null}'",
        [Date.now()],
      )
    } finally {
      db.close()
    }
  } catch {
    // Non-fatal: Desktop may not be installed or sqlite may be unavailable.
  }
}

async function setup(ctx: any): Promise<void> {
  // Set proxy env and register hooks immediately (0ms) so OpenCode startup and
  // new-chat initialization never block on daemon boot.
  ensureProxyEnv()
  ensurePoolWatch()
  void ensureDaemonRunning()
  void clearDesktopFreeLimit()

  if (typeof ctx?.session?.hook !== "function") return

  try {
    // Only hook model.request (not http.request): OpenCode already passes all
    // session & parent-session headers here, and omitting http.request keeps
    // native zero-copy SSE streaming without Response re-wrapping overhead.
    await ctx.session.hook("model.request", (event: any) => {
      const sid = String(event?.sessionID ?? "")
      if (sid && event?.headers) {
        applySessionAlias(event.headers, sid)
      }
    })
  } catch {}

  await ctx.session.hook("retry", async (event: any) => {
    const errType = String(event?.error?.type ?? "")
    const errMsg = errorText(event?.error)
    const status = Number(event?.error?.status ?? event?.error?.statusCode ?? 0)
    const sid = String(event?.sessionID ?? "")
    const attempt = Number(event?.attempt ?? 2)

    // FREE-LIMIT: kuota provider habis, bukan masalah jaringan. Dipisah dari
    // transport karena penanganannya beda: ganti upstream (IP) tanpa sesi baru
    // dan tanpa menyentuh poolDownDelay().
    const isFreeLimit =
      errType === "provider.free-limit" ||
      (isOpenCodeProvider(event) &&
        (status === 429 ||
          /quota|FreeUsageLimitError|free.?usage.?limit|free.?limit|today's free messages|rate.?limit|too many requests/i.test(errMsg)))

    if (!isFreeLimit) {
      // Self-heal proxy/tunnel failures invisibly. A plain reset (no rotate) is
      // retried first: usque often closes an idle tunnel and the retry alone
      // re-opens it. Rotator /rotate only sweeps tunnels idle for --rotate-idle
      // ms (default 15 min), so rotating never kills an in-flight stream; the
      // epoch bump still forces the retry onto a fresh CONNECT (new device/IP).
      //
      // ERR_PROXY_TUNNEL / 502 / 503 / ECONNREFUSED mean the local pool is down
      // (port 8899 closed). pool-watch.ps1 brings it back within seconds, so
      // keep the step alive for the whole retry budget with a 2 s pause instead
      // of giving up at attempt 4 and showing a failed step in the UI.
      const isTransport =
        errType === "provider.transport" ||
        /ECONNREFUSED|Unable to connect|ERR_PROXY_TUNNEL|502 Bad Gateway|503 Service|ECONNRESET|socket connection was closed/i.test(
          errMsg,
        )
      if (attempt <= MAX_ATTEMPTS && isTransport) {
        const poolDown = /ERR_PROXY_TUNNEL|502 Bad Gateway|503 Service|ECONNREFUSED|Unable to connect/i.test(errMsg)
        if (poolDown) ensurePoolWatch()
        const wasUp = await isDaemonHealthy()
        const up = wasUp || (await ensureDaemonRunning())
        if (up) {
          ensureProxyEnv()
          if (wasUp && attempt >= 3 && isOpenCodeProvider(event)) {
            if (sid) rotateSessionAlias(sid)
            await requestRotate(event, "proxy.transport-error")
          }
          const decision = { retry: true, delay: poolDown ? poolDownDelay(attempt) : 150 }
          event.decision = decision
          return decision
        }
        // Daemon belum hidup (boot lambat / shutdown saat fallback). Jangan
        // biarkan langkah gagal sebelum supervisor selesai; tetap retry dengan
        // delay yang sama panjangnya dengan jendela fallback.
        if (poolDown) {
          const decision = { retry: true, delay: poolDownDelay(attempt) }
          event.decision = decision
          return decision
        }
      }
      return
    }

    if (attempt > MAX_ATTEMPTS) return { retry: false, delay: 0 }

    // Mode kampus (HTTP-CONNECT): daemon tidak bisa sync-rotate, jadi buang
    // hanya upstream yang kena free-limit lewat rotator /burn. Tanpa sesi baru:
    // kuota tetap milik provider yang sama, yang berubah hanya jalur egress.
    if (campusEgress()) {
      const campusDecision = await campusFreeLimitDecision(event)
      if (campusDecision) {
        void clearDesktopFreeLimit()
        event.decision = campusDecision
        return campusDecision
      }
      if (attempt < MAX_ATTEMPTS) {
        const backoff = { retry: true, delay: 3000 }
        event.decision = backoff
        return backoff
      }
      return { retry: false, delay: 0 }
    }

    await ensureDaemonRunning()
    ensureProxyEnv()
    if (sid) rotateSessionAlias(sid)
    const decision = await requestRotate(event, "provider.free-limit")
    if (!decision) {
      if (attempt < MAX_ATTEMPTS) {
        // Give the MASQUE pool / network a brief window to recover before
        // letting OpenCode emit session.step.failed and lock the Desktop UI.
        const backoff = { retry: true, delay: 3000 }
        event.decision = backoff
        return backoff
      }
      return { retry: false, delay: 0 }
    }
    void clearDesktopFreeLimit()
    event.decision = decision
    return decision
  })
}

export default {
  id: "unlimitedcode",
  setup,
}

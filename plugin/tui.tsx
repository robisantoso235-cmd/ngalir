import { spawn } from "node:child_process"
import { existsSync, readFileSync, statSync, unlinkSync, writeFileSync } from "node:fs"
import { homedir } from "node:os"
import { join } from "node:path"
import { createMemo, createSignal, For, onCleanup, onMount, Show } from "solid-js"

const DEFAULT_CONTROL = "http://127.0.0.1:42988"
const ROTATE_TIMEOUT_MS = 55_000

// Nama yang tampil di UI. Path, nama binary, dan ID internal tetap
// "unlimitedcode" supaya plugin/daemon yang sudah terpasang tidak berubah.
const BRAND = "NGALIR"
const CREDIT = "By @robims"

const WINDOWS = ["24h", "7d", "30d", "All"] as const
type WindowKey = (typeof WINDOWS)[number]

type Bucket = {
  inTok: number
  outTok: number
  cacheTok: number
  turns: number
}

type ModelAgg = {
  total: number
  turns: number
  speedTok: number
  speedSec: number
}

type FullStats = {
  buckets: Record<WindowKey, Bucket>
  byModel: Record<WindowKey, Map<string, ModelAgg>>
  cacheRatio: number
  avgTps: string
  streak: number
  peakHour: number
  sinceLabel: string
  error?: string
}

function stateHome(): string {
  if (process.env.UNLIMITEDCODE_HOME) return process.env.UNLIMITEDCODE_HOME
  if (process.platform === "win32" && process.env.LOCALAPPDATA) {
    return join(process.env.LOCALAPPDATA, "UnlimitedCode")
  }
  if (process.env.XDG_STATE_HOME) return join(process.env.XDG_STATE_HOME, "unlimitedcode")
  return join(homedir(), ".local", "state", "unlimitedcode")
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

function installedBinary(): string {
  const name = process.platform === "win32" ? "unlimitedcode.exe" : "unlimitedcode"
  return join(stateHome(), name)
}

async function isDaemonHealthy(): Promise<boolean> {
  try {
    const res = await fetch(controlURL() + "/health", { signal: AbortSignal.timeout(800) })
    return res.ok
  } catch {
    return false
  }
}

async function ensureDaemonRunning(): Promise<boolean> {
  if (await isDaemonHealthy()) return true
  // Give the OpenCode server plugin a brief head start so it owns --parent-pid.
  await new Promise((r) => setTimeout(r, 300))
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
  const deadline = Date.now() + 20_000
  while (Date.now() < deadline) {
    if (await isDaemonHealthy()) return true
    await new Promise((r) => setTimeout(r, 250))
  }
  return false
}

// Mode egress http-connect tidak punya slot MASQUE, jadi daemon tidak mengirim
// field `pool` dan UI menampilkan "pool 0/0" walaupun rotasi jalan (rotator yang
// memutar upstream). Rotator menulis status nyata; pakai itu sebagai pool.
function rotatorPool(): any | null {
  const file =
    process.env.UNLIMITEDCODE_POOL_STATUS ||
    join(stateHome(), "campus", "pool-status.json")
  try {
    const doc = JSON.parse(readFileSync(file, "utf8"))
    if (typeof doc?.total !== "number" || typeof doc?.healthy !== "number") return null
    const age = Date.now() - Date.parse(doc.updated || "")
    if (!Number.isFinite(age) || age > 30_000) return null
    const ups = Array.isArray(doc.upstreams) ? doc.upstreams : []
    return {
      ready: doc.healthy,
      total: doc.total,
      active_ip: "",
      burnt_count: 0,
      slots: ups.map((u: any, i: number) => ({
        id: i,
        active: !u.cooldown,
        state: u.cooldown ? "cooldown" : "ready",
        ip: String(u.addr || "-"),
        colo: String(u.proto || "-"),
        recycles: Number(u.ok ?? 0),
      })),
    }
  } catch {
    return null
  }
}

// State overlay kampus (dibaca langsung dari file yang ditulis script PowerShell).
// UI butuh ini karena mode `http-connect` tidak punya slot MASQUE: pool, prefix,
// dan blacklist hidup di campus\, bukan di /status daemon.
type CampusDevice = { slot: number; prefix: string; ip: string; at: string }

type CampusUpstream = { addr: string; ok: number; cooldown: boolean }

// Antrean recycle pasca-/burn yang dilaporkan rotator di pool-status.json:
// phase "pending" = job masih dikerjakan pool-watch, "failed" = recycle gagal
// (cooldown 600 s tetap berjalan).
type CampusBurnRecycle = {
  addr: string
  phase: "pending" | "failed"
  reason: string
  oldPrefix: string
  newPrefix: string
}

type CampusState = {
  profile: string // home | campus | campus-fallback
  ssid: string
  reconciled: number
  pool: { total: number; healthy: number; updated: number; control: number; stale: boolean } | null
  upstreams: CampusUpstream[]
  burnt: number
  burntNext: number
  devices: CampusDevice[]
  burnRecycles: CampusBurnRecycle[]
}

let campusCache: { at: number; value: CampusState } | null = null

function readJSONFile(path: string): any {
  try {
    return JSON.parse(readFileSync(path, "utf8").replace(/^\uFEFF/, ""))
  } catch {
    return null
  }
}

function campusState(): CampusState {
  if (campusCache && Date.now() - campusCache.at < 1_500) return campusCache.value
  const base = join(stateHome(), "campus")
  const st = readJSONFile(join(base, "logs", "wifi-mode.state.json"))
  const ps = readJSONFile(join(base, "pool-status.json"))
  const burntDoc = readJSONFile(join(base, "warp", "burnt.json"))
  const prefDoc = readJSONFile(join(base, "warp", "prefixes.json"))

  const now = Date.now()
  let burnt = 0
  let burntNext = 0
  const prefixes = burntDoc?.prefixes && typeof burntDoc.prefixes === "object" ? burntDoc.prefixes : {}
  for (const key of Object.keys(prefixes)) {
    const exp = Number(prefixes[key]) * 1000
    if (!Number.isFinite(exp) || exp <= now) continue
    burnt++
    if (!burntNext || exp < burntNext) burntNext = exp
  }

  const devices: CampusDevice[] = []
  const devMap = prefDoc?.devices && typeof prefDoc.devices === "object" ? prefDoc.devices : {}
  for (const key of Object.keys(devMap)) {
    const slot = Number(key)
    if (!Number.isFinite(slot)) continue
    devices.push({
      slot,
      prefix: String(devMap[key]?.prefix || ""),
      ip: String(devMap[key]?.ip || ""),
      at: String(devMap[key]?.at || ""),
    })
  }
  devices.sort((a, b) => a.slot - b.slot)

  let pool: CampusState["pool"] = null
  const upstreams: CampusUpstream[] = []
  if (ps && typeof ps.total === "number" && typeof ps.healthy === "number") {
    const updated = Date.parse(String(ps.updated || "")) || 0
    pool = {
      total: ps.total,
      healthy: ps.healthy,
      updated,
      control: Number(ps.control ?? 0),
      stale: !updated || Date.now() - updated > 60_000,
    }
    for (const u of Array.isArray(ps.upstreams) ? ps.upstreams : []) {
      upstreams.push({
        addr: String(u?.addr || ""),
        ok: Number(u?.ok ?? 0),
        cooldown: Boolean(u?.cooldown),
      })
    }
  }

  const burnRecycles: CampusBurnRecycle[] = []
  for (const b of Array.isArray(ps?.burned) ? ps.burned : []) {
    const phase = String(b?.phase || "")
    if (phase !== "pending" && phase !== "failed") continue
    burnRecycles.push({
      addr: String(b?.addr || ""),
      phase,
      reason: String(b?.reason || ""),
      oldPrefix: String(b?.old_prefix || ""),
      newPrefix: String(b?.new_prefix || ""),
    })
  }

  const mode = String(readConfigJSON()?.egress?.mode || "")
  const profile = String(st?.profile || (mode === "http-connect" ? "campus" : mode ? "home" : ""))

  const value: CampusState = {
    profile,
    ssid: String(st?.ssid || ""),
    reconciled: Date.parse(String(st?.ts || "")) || 0,
    pool,
    upstreams,
    burnt,
    burntNext,
    devices,
    burnRecycles,
  }
  campusCache = { at: now, value }
  return value
}

// Pin manual (campus\manual.json) dibaca juga oleh wifi-mode.ps1: selama pin
// berlaku, pilihan pengguna menang atas SSID (watcher reconcile tiap 15 detik).
type ManualPin = { profile: string; until: number }

function readManualPin(): ManualPin | null {
  const doc = readJSONFile(join(stateHome(), "campus", "manual.json"))
  if (!doc?.profile) return null
  const until = Number(doc.until || 0)
  if (until > 0 && until * 1000 <= Date.now()) return null
  return { profile: String(doc.profile), until }
}

// Default 4 jam: pin adalah alat untuk MEMAKSA profil, bukan timer yang
// membongkar pool. wifi-mode.ps1 juga memperpanjang sendiri (sticky) selama
// pool sehat, jadi nilai ini hanya batas atas pilihan manual.
function writeManualPin(profile: string, minutes = 240): void {
  try {
    const until = Math.floor(Date.now() / 1000) + Math.max(1, minutes) * 60
    writeFileSync(
      join(stateHome(), "campus", "manual.json"),
      JSON.stringify({ profile, until, by: "tui", at: new Date().toISOString() }, null, 2) + "\n",
      "utf8",
    )
  } catch {}
}

function clearManualPin(): void {
  try {
    unlinkSync(join(stateHome(), "campus", "manual.json"))
  } catch {}
}

// Slot berikutnya untuk recycle: device dengan prefix paling lama terukur.
function nextRecycleSlot(cs: CampusState): number {
  if (cs.devices.length === 0) return 1
  const sorted = [...cs.devices].sort((a, b) => Date.parse(a.at || "0") - Date.parse(b.at || "0"))
  return sorted[0]?.slot || 1
}

async function controlCall(path: string, method = "GET", body?: any, timeoutMs = 8_000): Promise<any | null> {
  let token = controlToken()
  if (!token) {
    if (await ensureDaemonRunning()) {
      token = controlToken(true)
    }
    if (!token) return null
  }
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
    const data = await res.json().catch(() => null)
    if (data && path === "/status" && !data.pool) {
      const pool = rotatorPool()
      if (pool) data.pool = pool
    }
    return data
  } catch {
    return null
  } finally {
    clearTimeout(timer)
  }
}

function fmtNum(n: number): string {
  if (n >= 1_000_000_000) return (n / 1_000_000_000).toFixed(2) + "B"
  if (n >= 1_000_000) return (n / 1_000_000).toFixed(2) + "M"
  if (n >= 1_000) return (n / 1_000).toFixed(1) + "k"
  return String(Math.round(n))
}

function fmtTurns(n: number): string {
  return n.toLocaleString("en-US")
}

function installedSinceMs(): number {
  const home = stateHome()
  try {
    const raw = readFileSync(join(home, "installed_at"), "utf8").trim()
    const ts = Number(raw)
    if (Number.isFinite(ts) && ts > 0) return ts
  } catch {}
  try {
    const st = statSync(join(home, "config.json"))
    if (st.birthtimeMs > 0) return Math.floor(st.birthtimeMs)
    if (st.mtimeMs > 0) return Math.floor(st.mtimeMs)
  } catch {}
  return 0
}

function fmtSinceDate(ts: number): string {
  if (!ts) return ""
  try {
    return new Date(ts).toLocaleDateString("en-US", { month: "short", day: "numeric" })
  } catch {
    return ""
  }
}

function padR(s: string, n: number): string {
  return s.length >= n ? s.slice(0, n) : s + " ".repeat(n - s.length)
}

function padL(s: string, n: number): string {
  return s.length >= n ? s : " ".repeat(n - s.length) + s
}

// Shortens full IPv6 addresses for clean display & screenshot privacy:
// "2a09:bac5:b91:37cd::58f:34" -> "2a09:bac5::58f:34"
function shortenIPv6(ip: string): string {
  if (!ip || !ip.includes(":")) return ip || "-"
  const parts = ip.split(":").filter((p) => p.length > 0)
  if (parts.length <= 4) return ip
  return `${parts[0]}:${parts[1]}::${parts[parts.length - 2]}:${parts[parts.length - 1]}`
}

// Strict OpenCode free-tier filter: only provider "opencode" models with zero cost.
function isOpenCodeFree(parsed: any, modelId: string): boolean {
  const prov = String(parsed?.providerID || parsed?.model?.providerID || "").toLowerCase()
  if (prov && prov !== "opencode") return false
  const low = modelId.toLowerCase()
  if (low.endsWith("-free") || low === "big-pickle") return true
  if (prov === "opencode") {
    if (typeof parsed?.cost === "number") return parsed.cost === 0
    if (typeof parsed?.cost?.total === "number") return parsed.cost.total === 0
    if (!parsed?.cost) return true
  }
  return false
}

function computeStreakDays(dayKeys: Set<string>): number {
  let streak = 0
  const cursor = new Date()
  for (let i = 0; i < 365; i++) {
    const key = cursor.toISOString().slice(0, 10)
    if (dayKeys.has(key)) {
      streak++
    } else if (i > 0) {
      break
    }
    cursor.setDate(cursor.getDate() - 1)
  }
  return streak
}

function createScopeAcc() {
  const empty = (): Bucket => ({ inTok: 0, outTok: 0, cacheTok: 0, turns: 0 })
  return {
    buckets: {
      "24h": empty(),
      "7d": empty(),
      "30d": empty(),
      All: empty(),
    } as Record<WindowKey, Bucket>,
    byModel: {
      "24h": new Map<string, ModelAgg>(),
      "7d": new Map<string, ModelAgg>(),
      "30d": new Map<string, ModelAgg>(),
      All: new Map<string, ModelAgg>(),
    } as Record<WindowKey, Map<string, ModelAgg>>,
    activeDays: new Set<string>(),
    hourCounts: new Array<number>(24).fill(0),
    speedTok: 0,
    speedSec: 0,
  }
}

function addToScope(
  acc: ReturnType<typeof createScopeAcc>,
  windows: WindowKey[],
  inp: number,
  out: number,
  cache: number,
  mid: string,
  dt: Date,
  turnSpeedSec: number,
) {
  const total = inp + out + cache
  for (const w of windows) {
    const b = acc.buckets[w]
    b.inTok += inp
    b.outTok += out
    b.cacheTok += cache
    b.turns++

    const map = acc.byModel[w]
    const prev = map.get(mid) || { total: 0, turns: 0, speedTok: 0, speedSec: 0 }
    prev.total += total
    prev.turns++
    if (turnSpeedSec > 0 && out > 0) {
      prev.speedTok += out
      prev.speedSec += turnSpeedSec
    }
    map.set(mid, prev)
  }
  acc.activeDays.add(dt.toISOString().slice(0, 10))
  acc.hourCounts[dt.getHours()]++
  if (turnSpeedSec > 0 && out > 0) {
    acc.speedTok += out
    acc.speedSec += turnSpeedSec
  }
}

function finalizeScope(acc: ReturnType<typeof createScopeAcc>, sinceLabel: string): FullStats {
  const all = acc.buckets.All
  const cacheRatio =
    all.inTok + all.cacheTok > 0 ? Math.round((all.cacheTok / (all.inTok + all.cacheTok)) * 100) : 0
  const avgTps = acc.speedSec > 0 ? (acc.speedTok / acc.speedSec).toFixed(1) : "-"
  let peakHour = 0
  for (let h = 1; h < 24; h++) {
    if (acc.hourCounts[h] > acc.hourCounts[peakHour]) peakHour = h
  }
  return {
    buckets: acc.buckets,
    byModel: acc.byModel,
    cacheRatio,
    avgTps,
    streak: computeStreakDays(acc.activeDays),
    peakHour,
    sinceLabel,
  }
}

type CachedTurn = {
  t: number
  inp: number
  out: number
  cache: number
  mid: string
  sec: number
}

let cachedSinceMs = -1
let cachedCutoffMs = 0
let cachedTurns: CachedTurn[] = []

function parseFreeTurn(row: { time_created: number; data: string }): CachedTurn | null {
  let parsed: any
  try {
    parsed = JSON.parse(row.data)
  } catch {
    return null
  }
  const usage = parsed?.usage || parsed?.tokens
  if (!usage) return null
  const inp = Number(usage.input ?? usage.inputTokens ?? usage.promptTokens ?? 0)
  const out =
    Number(usage.output ?? usage.outputTokens ?? usage.completionTokens ?? 0) +
    Number(usage.reasoning ?? usage.reasoningTokens ?? 0)
  const cache = Number(usage.cache?.read ?? usage.cacheRead ?? usage.cachedInputTokens ?? 0)
  if (inp + out + cache <= 0) return null

  const mid = String(parsed?.model?.id || parsed?.modelID || "unknown")
  if (!isOpenCodeFree(parsed, mid)) return null

  const genStart = Number(parsed?.time?.firstToken || parsed?.time?.created || 0)
  const genEnd = Number(parsed?.time?.streamed || parsed?.time?.completed || 0)
  const sec = out > 0 && genEnd > genStart && genEnd - genStart < 300_000 ? (genEnd - genStart) / 1000 : 0
  return { t: Number(row.time_created), inp, out, cache, mid, sec }
}

async function loadTokenStats(): Promise<FullStats> {
  const sinceMs = installedSinceMs()
  const sinceLabel = fmtSinceDate(sinceMs)
  const emptyStats = (error: string): FullStats => ({
    ...finalizeScope(createScopeAcc(), sinceLabel),
    error,
  })

  const dataDir = process.env.XDG_DATA_HOME
    ? join(process.env.XDG_DATA_HOME, "opencode")
    : join(homedir(), ".local", "share", "opencode")
  const dbPath = join(dataDir, "opencode.db")
  if (!existsSync(dbPath)) {
    return emptyStats("No local OpenCode database found yet.")
  }

  try {
    const mod: any = await import("bun:sqlite")
    const Database = mod.Database || mod.default
    if (!Database) {
      return emptyStats("bun:sqlite is unavailable in this runtime.")
    }

    const db = new Database(dbPath, { readonly: true })
    try {
      const now = Date.now()
      const dayAgo = now - 86_400_000
      const weekAgo = now - 7 * 86_400_000
      const monthAgo = now - 30 * 86_400_000

      if (cachedSinceMs !== sinceMs || cachedCutoffMs < sinceMs) {
        cachedSinceMs = sinceMs
        cachedCutoffMs = sinceMs
        cachedTurns = []
      }
      const nextCutoffMs = Math.max(cachedCutoffMs, now - 120_000)
      const rows = db
        .query("SELECT time_created, data FROM session_message WHERE type = 'assistant' AND time_created >= ?")
        .all(cachedCutoffMs) as Array<{ time_created: number; data: string }>

      const liveTail: CachedTurn[] = []
      for (const row of rows) {
        const turn = parseFreeTurn(row)
        if (!turn) continue
        if (turn.t < nextCutoffMs) {
          cachedTurns.push(turn)
        } else {
          liveTail.push(turn)
        }
      }
      cachedCutoffMs = nextCutoffMs

      const freeAcc = createScopeAcc()
      const foldTurn = (turn: CachedTurn) => {
        const windows: WindowKey[] = ["All"]
        if (turn.t >= monthAgo) windows.push("30d")
        if (turn.t >= weekAgo) windows.push("7d")
        if (turn.t >= dayAgo) windows.push("24h")
        addToScope(freeAcc, windows, turn.inp, turn.out, turn.cache, turn.mid, new Date(turn.t), turn.sec)
      }

      for (let i = 0; i < cachedTurns.length; i++) foldTurn(cachedTurns[i])
      for (let i = 0; i < liveTail.length; i++) foldTurn(liveTail[i])

      if (freeAcc.buckets.All.turns === 0) {
        return emptyStats(
          sinceLabel
            ? `No OpenCode free-tier turns recorded since ${sinceLabel}.`
            : "No OpenCode free-tier turns recorded yet.",
        )
      }

      return finalizeScope(freeAcc, sinceLabel)
    } finally {
      db.close()
    }
  } catch (err: any) {
    return emptyStats(`Failed to read local DB: ${err?.message || err}`)
  }
}

function readSkippedVersion(): string {
  try {
    return readFileSync(join(stateHome(), "update_skip"), "utf8").trim()
  } catch {
    return ""
  }
}

function writeSkippedVersion(tag: string): void {
  try {
    writeFileSync(join(stateHome(), "update_skip"), tag.trim() + "\n")
  } catch {}
}

async function promptUpdateDialog(context: any, currentVersion: string, tag: string): Promise<void> {
  const choice = await context.ui.dialog.select({
    title: `${BRAND} update available (${tag})`,
    placeholder: "Install the latest release?",
    options: [
      {
        title: "Update now",
        value: "update",
        description: `Download, verify SHA-256 & install ${tag} (current v${currentVersion || "?"})`,
      },
      {
        title: "Later",
        value: "later",
        description: "Remind me next time OpenCode starts",
      },
      {
        title: `Skip ${tag}`,
        value: "skip",
        description: "Ignore this release",
      },
    ],
  })
  if (choice === "update") {
    await doApplyUpdate(context, tag)
  } else if (choice === "skip") {
    writeSkippedVersion(tag)
  }
}

async function doApplyUpdate(context: any, tag: string): Promise<void> {
  const bin = installedBinary()
  if (!existsSync(bin)) {
    context.ui.toast.show({
      title: BRAND,
      message: "Installed binary not found (run unlimitedcode install)",
      variant: "error",
      duration: 4500,
    })
    return
  }
  context.ui.toast.show({
    title: BRAND,
    message: `Updating to ${tag}…`,
    variant: "info",
    duration: 4000,
  })
  const ok = await new Promise<boolean>((resolve) => {
    try {
      const childEnv = { ...process.env }
      delete childEnv.HTTPS_PROXY
      delete childEnv.HTTP_PROXY
      delete childEnv.https_proxy
      delete childEnv.http_proxy
      const child = spawn(bin, ["update", "--yes"], {
        stdio: "ignore",
        windowsHide: true,
        env: childEnv,
      })
      child.on("close", (code) => resolve(code === 0))
      child.on("error", () => resolve(false))
    } catch {
      resolve(false)
    }
  })
  if (ok) {
    await ensureDaemonRunning()
    context.ui.toast.show({
      title: BRAND,
      message: `Updated to ${tag} — restart OpenCode to reload UI`,
      variant: "success",
      duration: 6000,
    })
  } else {
    context.ui.toast.show({
      title: BRAND,
      message: `Update failed — run "unlimitedcode update" in terminal`,
      variant: "error",
      duration: 5000,
    })
  }
}

// Mode http-connect: daemon balas {"status":"disabled"}; rotator yang memutar.
// Tutup tunnel lama supaya CONNECT berikutnya keluar lewat device WARP lain.
// Return: jumlah tunnel yang ditutup, atau null kalau rotator tidak bisa dihubungi.
async function rotateViaRotator(): Promise<number | null> {
  const file =
    process.env.UNLIMITEDCODE_POOL_STATUS ||
    join(stateHome(), "campus", "pool-status.json")
  let port = 0
  try {
    const doc = JSON.parse(readFileSync(file, "utf8"))
    const age = Date.now() - Date.parse(doc?.updated || "")
    if (Number.isFinite(age) && age <= 30_000) port = Number(doc?.control || 0)
  } catch {}
  if (!port) port = Number(process.env.UNLIMITEDCODE_ROTATOR_PORT || 0)
  if (!port) return null
  const controller = new AbortController()
  const timer = setTimeout(() => controller.abort(), 8000)
  try {
    const res = await fetch(`http://127.0.0.1:${port}/rotate`, {
      method: "POST",
      signal: controller.signal,
    })
    if (!res.ok) return null
    const data = await res.json().catch(() => null)
    return data?.status === "ok" ? Number(data?.closed ?? 0) : null
  } catch {
    return null
  } finally {
    clearTimeout(timer)
  }
}

async function doRotate(context: any): Promise<any | null> {
  context.ui.toast.show({
    title: BRAND,
    message: "Rotating egress IP…",
    variant: "info",
    duration: 2000,
  })
  const res = await controlCall("/rotate", "POST", {}, ROTATE_TIMEOUT_MS)
  let closed = res?.status === "ok" ? null : await rotateViaRotator()
  // Mode http-connect tapi pool mati: nyalakan dulu, lalu putar.
  if (res?.status !== "ok" && closed === null && (await ensureCampusPool(context, true))) {
    closed = await rotateViaRotator()
  }
  const st = await controlCall("/status", "GET", undefined, 2_000)
  const ip = shortenIPv6(st?.pool?.active_ip || "?")
  if (res?.status === "ok") {
    context.ui.toast.show({
      title: BRAND,
      message: `Rotated in ${res.duration_ms ?? 0}ms → ${ip}`,
      variant: "success",
      duration: 4000,
    })
  } else if (closed !== null) {
    context.ui.toast.show({
      title: BRAND,
      message: `Rotator: ${closed} tunnel ditutup — CONNECT berikutnya lewat device WARP lain (rotate daemon memang off di mode http-connect)`,
      variant: "success",
      duration: 5000,
    })
  } else {
    const why =
      res?.status === "disabled"
        ? "rotate daemon off (egress http-connect) dan rotator 8899 tidak menjawab"
        : res?.error || "daemon unreachable"
    context.ui.toast.show({
      title: BRAND,
      message: `Rotate gagal: ${why}`,
      variant: "error",
      duration: 6000,
    })
  }
  return st
}

// Recycle satu slot ala repo: enroll kunci P-256 baru ke record yang sama
// (PATCH /reg/{id}), tulis warp-N.json, restart usque device itu, lalu ukur
// prefix /64-nya. Jumlah device tetap; ini yang dipakai pool kampus.
async function doRecycleSlot(context: any, slot: number): Promise<void> {
  const script = join(stateHome(), "campus", "recycle.ps1")
  if (!existsSync(script)) {
    context.ui.toast.show({
      title: BRAND,
      message: `campus\\recycle.ps1 tidak ada — skrip recycle belum terpasang`,
      variant: "error",
      duration: 6_000,
    })
    return
  }
  context.ui.toast.show({
    title: BRAND,
    message: `Recycle device ${slot}: kunci baru + restart usque (20-40s)…`,
    variant: "info",
    duration: 45_000,
  })
  const result = await new Promise<{ code: number; text: string }>((resolve) => {
    let text = ""
    let settled = false
    const finish = (code: number) => {
      if (settled) return
      settled = true
      resolve({ code, text })
    }
    let child: any
    try {
      child = spawn(
        "powershell.exe",
        ["-NoProfile", "-ExecutionPolicy", "Bypass", "-File", script, "-Slot", String(slot), "-StartDevice"],
        { windowsHide: true, stdio: ["ignore", "pipe", "pipe"] },
      )
    } catch {
      finish(-1)
      return
    }
    const push = (chunk: any) => {
      text += String(chunk)
      if (text.length > 20_000) text = text.slice(-20_000)
    }
    child.stdout?.on("data", push)
    child.stderr?.on("data", push)
    child.on("error", () => finish(-1))
    child.on("close", (code: number) => finish(code ?? -1))
    const timer = setTimeout(() => {
      try {
        child.kill()
      } catch {}
      finish(-2)
    }, 150_000)
    if (typeof timer.unref === "function") timer.unref()
  })
  campusCache = null
  const dev = campusState().devices.find((d) => d.slot === slot)
  if (result.code === 0 && dev) {
    context.ui.toast.show({
      title: BRAND,
      message: `Device ${slot} → ${dev.prefix} · kunci baru, device tetap ${campusState().devices.length || 4}`,
      variant: "success",
      duration: 6_000,
    })
    return
  }
  const tail = result.text
    .trim()
    .split(/\r?\n/)
    .filter((line) => line.trim().length > 0)
    .slice(-2)
    .join(" ")
  context.ui.toast.show({
    title: BRAND,
    message: `Recycle device ${slot} gagal: ${tail || `exit ${result.code}`}`,
    variant: "error",
    duration: 9_000,
  })
}

// Rotator pool (campus) dianggap hidup kalau 8899 menjawab; root-nya balas 405,
// yang penting bukan error koneksi.
async function rotatorReachable(): Promise<boolean> {
  try {
    await fetch("http://127.0.0.1:8899/", { signal: AbortSignal.timeout(1200) })
    return true
  } catch {
    return false
  }
}


// Nyalakan pool kampus (usque --http2 + rotator 8899) kalau belum menjawab.
// Tombol "Switch to HTTPS" / "Retry HTTPS pool" memakai ini supaya tidak perlu
// menjalankan pool-on.ps1 manual.
async function ensureCampusPool(context: any, quiet = false): Promise<boolean> {
  if (await rotatorReachable()) return true
  const script = join(stateHome(), "campus", "pool-on.ps1")
  if (!existsSync(script)) {
    if (!quiet) {
      context.ui.toast.show({
        title: BRAND,
        message: "campus\pool-on.ps1 tidak ada - overlay kampus belum terpasang",
        variant: "error",
        duration: 7000,
      })
    }
    return false
  }
  if (!quiet) {
    context.ui.toast.show({
      title: BRAND,
      message: "Menyalakan pool campus: usque --http2 + rotator (1-2 menit)…",
      variant: "info",
      duration: 180_000,
    })
  }
  const child = spawn(
    "powershell",
    ["-NoProfile", "-ExecutionPolicy", "Bypass", "-File", script, "-Http2", "-NoRestart", "-Quick"],
    { windowsHide: true, stdio: ["ignore", "pipe", "pipe"] },
  )
  let tail = ""
  const grab = (chunk: Buffer) => {
    tail = (tail + chunk.toString()).slice(-4000)
  }
  child.stdout?.on("data", grab)
  child.stderr?.on("data", grab)
  let failed = false
  child.on("exit", (code) => {
    if (code !== 0) failed = true
  })
  const deadline = Date.now() + 180_000
  while (Date.now() < deadline) {
    await new Promise((r) => setTimeout(r, 1500))
    if (await rotatorReachable()) break
    if (failed) break
  }
  if (!(await rotatorReachable())) {
    try {
      child.kill()
    } catch {}
    if (!quiet) {
      const last = tail
        .trim()
        .split(/\r?\n/)
        .filter((line) => line.trim().length > 0)
        .slice(-2)
        .join(" ")
      context.ui.toast.show({
        title: BRAND,
        message: `Pool campus gagal menyala${last ? `: ${last}` : ""} - cek campus\logs\pool-on.last.out`,
        variant: "error",
        duration: 10_000,
      })
    }
    return false
  }
  if (!quiet) {
    context.ui.toast.show({
      title: BRAND,
      message: "Pool campus hidup: rotator 8899 siap",
      variant: "success",
      duration: 4000,
    })
  }
  return true
}

// Kebalikannya: matikan usque/rotator sebelum pindah ke MASQUE supaya tidak
// ada proses pool yang tertinggal.
async function stopCampusPool(): Promise<void> {
  if (!(await rotatorReachable())) return
  const script = join(stateHome(), "campus", "pool-off.ps1")
  if (!existsSync(script)) return
  await new Promise<void>((resolve) => {
    const child = spawn(
      "powershell",
      ["-NoProfile", "-ExecutionPolicy", "Bypass", "-File", script, "-NoRestart"],
      { windowsHide: true, stdio: "ignore" },
    )
    const timer = setTimeout(() => {
      try {
        child.kill()
      } catch {}
      resolve()
    }, 25_000)
    child.on("exit", () => {
      clearTimeout(timer)
      resolve()
    })
    child.on("error", () => {
      clearTimeout(timer)
      resolve()
    })
  })
}

// Tombol egress: "masque" = WARP native di dalam daemon (wifi biasa / QUIC),
// "http-connect" = pool usque + rotator (UNDIPConnect, karena UDP diblokir).
async function doSwitchEgress(context: any, mode: "masque" | "http-connect"): Promise<any | null> {
  const label = mode === "masque" ? "MASQUE" : "HTTPS (http-connect)"
  const cfg = readConfigJSON()
  if (!cfg) {
    context.ui.toast.show({
      title: BRAND,
      message: `config.json tidak terbaca di ${stateHome()}`,
      variant: "error",
      duration: 5000,
    })
    return null
  }
  if (String(cfg?.egress?.mode || "") === mode) {
    // Config sudah http-connect tapi pool mati (mis. habis reboot): nyalakan.
    if (mode === "http-connect" && !(await ensureCampusPool(context))) return null
    context.ui.toast.show({
      title: BRAND,
      message: `Egress sudah ${label}`,
      variant: "info",
      duration: 2500,
    })
    return await controlCall("/status", "GET", undefined, 2_000)
  }
  if (mode === "http-connect") {
    if (!(await ensureCampusPool(context))) return null
  } else {
    await stopCampusPool()
  }
  // Sumber kebenaran config ada di campus\profiles (struktur repo):
  //   masque       -> profiles\home.json    (default repo: pool_size, passthrough, rotate ON)
  //   http-connect -> profiles\campus.json  (upstream rotator 8899)
  // Kalau profil tidak ada, jatuh ke bentuk lama supaya UI tetap bisa dipakai.
  const profileName = mode === "http-connect" ? "campus" : "home"
  let nextConfig: any = null
  try {
    nextConfig = JSON.parse(readFileSync(join(stateHome(), "campus", "profiles", `${profileName}.json`), "utf8"))
  } catch {
    nextConfig = {
      ...cfg,
      egress: mode === "http-connect" ? { mode, upstream: "http://127.0.0.1:8899" } : { mode },
    }
  }
  try {
    const stamp = new Date().toISOString().replace(/[-:T.]/g, "").slice(0, 14)
    writeFileSync(
      join(stateHome(), `config.json.bak-egress-${stamp}`),
      JSON.stringify(cfg, null, 4) + "\n",
      "utf8",
    )
    writeFileSync(join(stateHome(), "config.json"), JSON.stringify(nextConfig, null, 4) + "\n", "utf8")
    // Watcher reconcile tiap 15 detik dan akan menimpa pilihan ini dengan
    // profil SSID. Pin manual (campus\manual.json, default 4 jam) membuat
    // pilihan menang; wifi-mode memperpanjangnya sendiri selama pool sehat.
    writeManualPin(profileName)
  } catch (e: any) {
    context.ui.toast.show({
      title: BRAND,
      message: `Gagal menulis config.json: ${e?.message || e}`,
      variant: "error",
      duration: 6000,
    })
    return null
  }
  context.ui.toast.show({
    title: BRAND,
    message: `Egress → ${label}, restart daemon…`,
    variant: "info",
    duration: 2500,
  })
  const st = await doRestartDaemon(context)
  if (st) {
    context.ui.toast.show({
      title: BRAND,
      message: st.pool?.active_ip
        ? `Egress ${label} aktif · ${shortenIPv6(st.pool.active_ip)} · pin 30m`
        : `Egress ${label} aktif · pin manual 30m`,
      variant: "success",
      duration: 5000,
    })
  }
  return st
}

async function doRestartDaemon(context: any): Promise<any | null> {
  context.ui.toast.show({
    title: BRAND,
    message: "Restarting daemon…",
    variant: "info",
    duration: 2500,
  })
  await controlCall("/shutdown", "POST", {}, 2_000)
  const stopDeadline = Date.now() + 2_500
  while (Date.now() < stopDeadline) {
    if (!(await isDaemonHealthy())) break
    await new Promise((r) => setTimeout(r, 150))
  }
  const ok = await ensureDaemonRunning()
  const st = ok ? await controlCall("/status", "GET", undefined, 2_000) : null
  if (st) {
    context.ui.toast.show({
      title: BRAND,
      message: `Daemon online · ${shortenIPv6(st.pool?.active_ip || "?")}`,
      variant: "success",
      duration: 4000,
    })
  } else {
    context.ui.toast.show({
      title: BRAND,
      message: "Daemon failed to start (run unlimitedcode doctor)",
      variant: "error",
      duration: 4500,
    })
  }
  return st
}

// Kembali ke otomatis: hapus pin, jalankan reconcile sekali supaya profil
// langsung mengikuti SSID (tanpa menunggu interval watcher 15 detik).
async function doSetAuto(context: any): Promise<any | null> {
  clearManualPin()
  campusCache = null
  const script = join(stateHome(), "campus", "wifi-mode.ps1")
  context.ui.toast.show({
    title: BRAND,
    message: "Auto: hapus pin, ikut SSID…",
    variant: "info",
    duration: 2500,
  })
  if (existsSync(script)) {
    await new Promise<void>((resolve) => {
      let settled = false
      const done = () => {
        if (settled) return
        settled = true
        resolve()
      }
      try {
        const child = spawn(
          "powershell.exe",
          ["-NoProfile", "-ExecutionPolicy", "Bypass", "-File", script, "-Once"],
          { windowsHide: true, stdio: "ignore" },
        )
        child.on("error", done)
        child.on("close", done)
        const timer = setTimeout(() => {
          try {
            child.kill()
          } catch {}
          done()
        }, 120_000)
        if (typeof timer.unref === "function") timer.unref()
      } catch {
        done()
      }
    })
  }
  campusCache = null
  const cs = campusState()
  let st = await controlCall("/status", "GET", undefined, 2_000)
  if (!st) {
    controlToken(true)
    st = await controlCall("/status", "GET", undefined, 2_000)
  }
  context.ui.toast.show({
    title: BRAND,
    message: `Auto → ${cs.profile || "?"}${cs.ssid ? ` (${cs.ssid})` : ""}`,
    variant: "success",
    duration: 4000,
  })
  return st
}

function themeColors(context: any) {
  const root = context.theme
  const surface = typeof root?.surface === "function" ? root.surface("dialog") : root
  const accent =
    root?.categorical?.[0]?.[200] ??
    surface?.text?.action?.primary?.base ??
    surface?.text?.base
  return {
    base: surface.text.base,
    muted: surface.text.muted,
    accent,
    border: surface.border?.base ?? surface.text.muted,
    ok: surface.text.feedback.success.base,
    warn: surface.text.feedback.warning.base,
    err: surface.text.feedback.error.base,
  }
}

function StatsDialog(props: { context: any; stats: FullStats; initialStatus: any }) {
  const [winIdx, setWinIdx] = createSignal(3) // Default: All

  const activeWindow = createMemo(() => WINDOWS[winIdx()])

  const topModels = createMemo(() => {
    const w = activeWindow()
    const map = props.stats.byModel[w]
    const b = props.stats.buckets[w]
    const grandTotal = Math.max(1, b.inTok + b.outTok + b.cacheTok)
    const entries = [...map.entries()].sort((a, b2) => b2[1].total - a[1].total).slice(0, 6)
    const maxTok = entries[0]?.[1].total || 1
    return entries.map(([name, info]) => {
      const pct = Math.round((info.total / grandTotal) * 100)
      const filled = Math.max(0, Math.min(14, Math.round((info.total / maxTok) * 14)))
      const tps = info.speedSec > 0 ? `${Math.round(info.speedTok / info.speedSec)} tok/s` : "—"
      return {
        name,
        filled,
        empty: 14 - filled,
        pct,
        total: fmtNum(info.total),
        turns: `${info.turns}t`,
        tps,
      }
    })
  })

  props.context.keymap.layer(() => ({
    mode: "modal",
    commands: [
      {
        bind: "tab",
        title: "Cycle window",
        group: BRAND,
        run() {
          setWinIdx((i) => (i + 1) % WINDOWS.length)
        },
      },
    ],
  }))

  const c = () => themeColors(props.context)

  const proxyState = createMemo(() => {
    const st = props.initialStatus
    const cs = campusState()
    const campus = String(st?.egress?.mode || "") === "http-connect"
    if (!st) return { label: "OFFLINE", color: c().err, ip: "-", rot: 0, burnt: 0, campus }
    if (campus) {
      return {
        label: "CAMPUS",
        color: c().ok,
        ip: cs.pool && !cs.pool.stale ? `${cs.pool.healthy}/${cs.pool.total} dev` : "pool offline",
        rot: cs.burnt,
        burnt: cs.burnt,
        campus,
      }
    }
    return {
      label: cs.profile === "campus-fallback" ? "DIRECT" : "AUTO",
      color: c().ok,
      ip: shortenIPv6(st.pool?.active_ip || "?"),
      rot: Number(st.hop?.count ?? 0),
      burnt: Number(st.pool?.burnt_count ?? 0),
      campus,
    }
  })

  const tableRows: Array<{ key: WindowKey; label: string }> = [
    { key: "24h", label: "24h" },
    { key: "7d", label: "7d" },
    { key: "30d", label: "30d" },
    { key: "All", label: "All time" },
  ]

  return (
    <box paddingLeft={3} paddingRight={3} paddingTop={1} paddingBottom={1} flexDirection="column" gap={1} width="100%">
      <box flexDirection="column" width="100%">
        <box flexDirection="row" justifyContent="space-between" width="100%">
          <text fg={c().base}>
            <b>{BRAND}</b>
            <span style={{ fg: c().muted }}>
              {props.stats.sinceLabel ? ` · Free Stats (since ${props.stats.sinceLabel})` : " · Free Stats"}
            </span>
          </text>
          <box flexDirection="row" gap={1}>
            <For each={WINDOWS}>
              {(w, idx) => (
                <text fg={winIdx() === idx() ? c().accent : c().muted}>
                  {winIdx() === idx() ? `[${w}]` : w}
                </text>
              )}
            </For>
            <text fg={c().muted}>{"  esc"}</text>
          </box>
        </box>
        <box flexDirection="row" justifyContent="flex-end" width="100%">
          <text fg={c().muted}>{CREDIT}</text>
        </box>
        <box width="100%" height={1} border={["bottom"]} borderColor={c().border} />
      </box>

      <Show
        when={!props.stats.error}
        fallback={<text fg={c().warn}>{props.stats.error}</text>}
      >
        <box flexDirection="column" width="100%">
          <box flexDirection="row" justifyContent="space-between" width="100%">
            <text fg={c().muted}>{padR("Window", 10)}</text>
            <text fg={c().muted}>
              {padL("Turns", 9) +
                padL("Input", 11) +
                padL("Output", 11) +
                padL("Cache", 12) +
                padL("Total", 12)}
            </text>
          </box>
          <For each={tableRows}>
            {(row) => {
              const b = () => props.stats.buckets[row.key]
              const tot = () => b().inTok + b().outTok + b().cacheTok
              const selected = () => activeWindow() === row.key
              return (
                <box flexDirection="row" justifyContent="space-between" width="100%">
                  <text fg={selected() ? c().accent : c().muted}>{padR(row.label, 10)}</text>
                  <text fg={c().base}>
                    <span style={{ fg: c().base }}>{padL(fmtTurns(b().turns), 9)}</span>
                    <span style={{ fg: c().muted }}>{padL(fmtNum(b().inTok), 11)}</span>
                    <span style={{ fg: c().muted }}>{padL(fmtNum(b().outTok), 11)}</span>
                    <span style={{ fg: c().muted }}>{padL(fmtNum(b().cacheTok), 12)}</span>
                    <span style={{ fg: c().base }}>
                      <b>{padL(fmtNum(tot()), 12)}</b>
                    </span>
                  </text>
                </box>
              )
            }}
          </For>
        </box>

        <box flexDirection="row" justifyContent="space-between" width="100%">
          <text fg={c().muted}>
            {"Cache Hit "}
            <span style={{ fg: c().base }}>{`${props.stats.cacheRatio}%`}</span>
            {"  ·  Avg "}
            <span style={{ fg: c().base }}>{`${props.stats.avgTps} tok/s`}</span>
            {"  ·  Streak "}
            <span style={{ fg: c().base }}>{`${props.stats.streak}d`}</span>
            {"  ·  Peak "}
            <span style={{ fg: c().base }}>{`${String(props.stats.peakHour).padStart(2, "0")}:00`}</span>
          </text>
          <text fg={c().muted}>
            {proxyState().campus ? "burnt " : "429s "}
            <span style={{ fg: (proxyState().campus ? proxyState().burnt : proxyState().rot) > 0 ? c().warn : c().ok }}>
              {String(proxyState().campus ? proxyState().burnt : proxyState().rot)}
            </span>
          </text>
        </box>

        <box flexDirection="column" width="100%">
          <text fg={c().muted}>{`Top Free Models (${activeWindow()})`}</text>
          <Show
            when={topModels().length > 0}
            fallback={<text fg={c().muted}>{"No turns in this window."}</text>}
          >
            <For each={topModels()}>
              {(m) => (
                <box flexDirection="row" justifyContent="space-between" width="100%">
                  <text fg={c().base}>{padR(m.name, 26)}</text>
                  <text fg={c().base}>
                    <span style={{ fg: c().accent }}>{"━".repeat(m.filled)}</span>
                    <span style={{ fg: c().muted }}>{"─".repeat(m.empty)}</span>
                    <span style={{ fg: c().base }}>{padL(`${m.pct}%`, 5)}</span>
                    <span style={{ fg: c().base }}>{padL(m.total, 9)}</span>
                    <span style={{ fg: c().muted }}>{padL(m.turns, 7)}</span>
                    <span style={{ fg: c().muted }}>{padL(m.tps, 10)}</span>
                  </text>
                </box>
              )}
            </For>
          </Show>
        </box>
      </Show>

      <box flexDirection="column" width="100%">
        <box width="100%" height={1} border={["top"]} borderColor={c().border} />
        <box flexDirection="row" justifyContent="space-between" width="100%">
          <text fg={c().muted}>
            <span style={{ fg: proxyState().color }}>{"● "}</span>
            <span style={{ fg: c().base }}>{`Proxy ${proxyState().label}`}</span>
            {` · ${proxyState().ip} · `}
            {proxyState().campus
              ? `burnt ${proxyState().burnt}`
              : `rot ${proxyState().rot} · burnt ${proxyState().burnt}`}
          </text>
          <text fg={c().muted}>{"tab window"}</text>
        </box>
      </box>
    </box>
  )
}

function StatusDialog(props: { context: any; initialStatus: any }) {
  const [status, setStatus] = createSignal<any>(props.initialStatus)

  const c = () => themeColors(props.context)

  props.context.keymap.layer(() => ({
    mode: "modal",
    commands: [
      {
        bind: "r",
        title: "Rotate proxy",
        group: BRAND,
        async run() {
          const next = await doRotate(props.context)
          if (next) setStatus(next)
        },
      },
      {
        bind: "c",
        title: "Recycle device",
        group: BRAND,
        async run() {
          await doRecycleSlot(props.context, nextRecycleSlot(campusState()))
          const next = await controlCall("/status", "GET", undefined, 2_000)
          if (next) setStatus(next)
        },
      },
      {
        bind: "m",
        title: "Egress MASQUE",
        group: BRAND,
        async run() {
          const next = await doSwitchEgress(props.context, "masque")
          if (next) setStatus(next)
        },
      },
      {
        bind: "h",
        title: "Egress HTTPS (pool)",
        group: BRAND,
        async run() {
          const next = await doSwitchEgress(props.context, "http-connect")
          if (next) setStatus(next)
        },
      },
      {
        bind: "a",
        title: "Auto (ikut SSID)",
        group: BRAND,
        async run() {
          const next = await doSetAuto(props.context)
          if (next) setStatus(next)
        },
      },
      {
        bind: "x",
        title: "Restart daemon",
        group: BRAND,
        async run() {
          const next = await doRestartDaemon(props.context)
          if (next) setStatus(next)
        },
      },
    ],
  }))

  const slots = () => (Array.isArray(status()?.pool?.slots) ? status().pool.slots : [])
  const cs = () => campusState()
  const campus = () =>
    String(cs().profile || "").startsWith("campus") ||
    String(status()?.egress?.mode || "") === "http-connect"
  const pin = () => readManualPin()
  const pinText = () => {
    const p = pin()
    if (!p) return ""
    const clock = new Date(p.until * 1000).toLocaleTimeString("en-GB", { hour: "2-digit", minute: "2-digit" })
    return `${p.profile} s/d ${clock}`
  }
  const ago = (ts: number) => {
    if (!Number.isFinite(ts) || !ts) return "-"
    const sec = Math.max(0, Math.round((Date.now() - ts) / 1000))
    if (sec < 90) return `${sec}s`
    if (sec < 5400) return `${Math.round(sec / 60)}m`
    return `${Math.round(sec / 3600)}h`
  }
  const burnPending = () => cs().burnRecycles.filter((b) => b.phase === "pending").length
  const burnFailed = () => cs().burnRecycles.filter((b) => b.phase === "failed").length
  const burnNote = () => {
    const job = cs().burnRecycles.find((b) => b.phase === "failed")
    if (job) return job.reason || "recycle gagal"
    return cs().burnRecycles.length > 0 ? "kunci baru · IP baru" : "—"
  }

  return (
    <box paddingLeft={3} paddingRight={3} paddingTop={1} paddingBottom={1} flexDirection="column" gap={1} width="100%">
      <box flexDirection="column" width="100%">
        <box flexDirection="row" justifyContent="space-between" width="100%">
          <text fg={c().base}>
            <b>{BRAND}</b>
            <span style={{ fg: c().muted }}>{campus() ? " · Campus · usque pool" : " · Home · MASQUE"}</span>
          </text>
          <text fg={c().muted}>{`${CREDIT} · esc`}</text>
        </box>
        <box width="100%" height={1} border={["bottom"]} borderColor={c().border} />
      </box>

      <Show
        when={status()}
        fallback={<text fg={c().err}>{`Daemon is not reachable on ${controlURL()}.`}</text>}
      >
        <box flexDirection="column" width="100%">
          <box flexDirection="row" justifyContent="space-between" width="100%">
            <text fg={c().muted}>
              {"Profile    "}
              <span style={{ fg: c().ok }}>{`● ${cs().profile || "auto"}`}</span>
            </text>
            <text fg={c().muted}>{`v${status().version || "?"}`}</text>
          </box>
          <box flexDirection="row" justifyContent="space-between" width="100%">
            <text fg={c().muted}>
              {"SSID       "}
              <span style={{ fg: c().base }}>{cs().ssid || "-"}</span>
            </text>
            <text fg={c().muted}>{`poll ${ago(cs().reconciled)}`}</text>
          </box>
          <Show when={pin()}>
            <box flexDirection="row" justifyContent="space-between" width="100%">
              <text fg={c().muted}>
                {"Pin        "}
                <span style={{ fg: c().warn }}>{pinText()}</span>
              </text>
              <text fg={c().muted}>{"a auto"}</text>
            </box>
          </Show>
          <box flexDirection="row" justifyContent="space-between" width="100%">
            <text fg={c().muted}>
              {"Egress     "}
              <span style={{ fg: c().base }}>{status().egress?.mode || "masque"}</span>
            </text>
            <Show
              when={campus()}
              fallback={
                <text fg={c().muted}>
                  {"Active IP "}
                  <span style={{ fg: c().accent }}>{shortenIPv6(status().pool?.active_ip || "?")}</span>
                </text>
              }
            >
              <text fg={c().muted}>
                {"Devices    "}
                <span style={{ fg: c().accent }}>
                  {cs().pool && !cs().pool.stale
                    ? `${cs().pool?.healthy ?? 0}/${cs().pool?.total ?? 0} up`
                    : "offline"}
                </span>
              </text>
            </Show>
          </box>
          <box flexDirection="row" justifyContent="space-between" width="100%">
            <text fg={c().muted}>
              {campus() ? "Rotator    " : "Rotations  "}
              <span style={{ fg: c().base }}>
                {campus()
                  ? `8899${cs().pool?.control ? ` · ctl ${cs().pool?.control}` : ""}`
                  : String(status().hop?.count ?? 0)}
              </span>
            </text>
            <text fg={c().muted}>
              {"Burnt "}
              <span style={{ fg: (campus() ? cs().burnt : status().pool?.burnt_count ?? 0) > 0 ? c().err : c().base }}>
                {String(campus() ? cs().burnt : status().pool?.burnt_count ?? 0)}
              </span>
              {campus() && cs().burntNext > 0
                ? ` · reset ${new Date(cs().burntNext).toLocaleTimeString("en-GB", { hour: "2-digit", minute: "2-digit" })}`
                : ""}
            </text>
          </box>
          <Show when={campus()}>
            <box flexDirection="row" justifyContent="space-between" width="100%">
              <text fg={c().muted}>
                {"Recycle    "}
                <span style={{ fg: burnPending() > 0 ? c().warn : c().base }}>{`${burnPending()} pending`}</span>
                {" · "}
                <span style={{ fg: burnFailed() > 0 ? c().err : c().base }}>{`${burnFailed()} failed`}</span>
              </text>
              <text fg={burnFailed() > 0 ? c().err : c().muted}>{burnNote()}</text>
            </box>
          </Show>
        </box>

        <Show when={campus()}>
          <box flexDirection="column" width="100%">
            <box flexDirection="row" justifyContent="space-between" width="100%">
              <text fg={c().muted}>{padR("Device", 10) + padR("Port", 8) + padR("State", 11)}</text>
              <text fg={c().muted}>{padR("Prefix /64 egress", 26) + padL("Measured", 9)}</text>
            </box>
            <For each={cs().devices}>
              {(d) => {
                const port = 11000 + d.slot
                const u = cs().upstreams.find((x) => x.addr.endsWith(`:${port}`))
                const st = !cs().pool || cs().pool.stale ? "◌ offline" : u?.cooldown ? "◌ cooldown" : u ? "● ready" : "○ idle"
                const color = st.startsWith("●") ? c().ok : c().warn
                return (
                  <box flexDirection="row" justifyContent="space-between" width="100%">
                    <text fg={c().muted}>
                      <span style={{ fg: c().base }}>{padR(`warp-${d.slot}`, 10)}</span>
                      <span style={{ fg: c().muted }}>{padR(`:${port}`, 8)}</span>
                      <span style={{ fg: color }}>{padR(st, 11)}</span>
                    </text>
                    <text fg={c().muted}>
                      <span style={{ fg: c().accent }}>{padR(d.prefix || "-", 26)}</span>
                      <span style={{ fg: c().muted }}>{padL(ago(Date.parse(d.at || "") || 0), 9)}</span>
                    </text>
                  </box>
                )
              }}
            </For>
            <Show when={cs().devices.length === 0}>
              <text fg={c().muted}>{"Belum ada hasil recycle (campus\\warp\\prefixes.json kosong)."}</text>
            </Show>
          </box>
        </Show>

        <Show when={!campus() && slots().length > 0}>
          <box flexDirection="column" width="100%">
            <box flexDirection="row" justifyContent="space-between" width="100%">
              <text fg={c().muted}>{padR("Slot", 10) + padR("State", 12)}</text>
              <text fg={c().muted}>{padR("IPv6 /64 Egress", 24) + padR("PoP", 8) + padL("Recycles", 10)}</text>
            </box>
            <For each={slots()}>
              {(sl: any) => {
                const icon = sl.active ? "● active" : sl.state === "ready" ? "○ warm" : `◌ ${sl.state}`
                const color = sl.active ? c().ok : sl.state === "ready" ? c().base : c().warn
                return (
                  <box flexDirection="row" justifyContent="space-between" width="100%">
                    <text fg={c().muted}>
                      <span style={{ fg: c().base }}>{padR(`slot-${sl.id}`, 10)}</span>
                      <span style={{ fg: color }}>{padR(icon, 12)}</span>
                    </text>
                    <text fg={c().muted}>
                      <span style={{ fg: sl.active ? c().accent : c().base }}>
                        {padR(shortenIPv6(sl.ip || "-"), 24)}
                      </span>
                      <span style={{ fg: c().muted }}>{padR(sl.colo || "-", 8)}</span>
                      <span style={{ fg: c().base }}>{padL(String(sl.recycles ?? 0), 10)}</span>
                    </text>
                  </box>
                )
              }}
            </For>
          </box>
        </Show>
      </Show>

      <box flexDirection="column" width="100%">
        <box width="100%" height={1} border={["top"]} borderColor={c().border} />
        <box flexDirection="row" justifyContent="space-between" width="100%">
          <text fg={c().muted}>{`Control ${controlURL().replace(/^https?:\/\//, "")}`}</text>
          <text fg={c().muted}>
            {campus()
              ? `r rot · c recyc · m masque${pin() ? " · a auto" : ""} · x rst`
              : `r rot · h https${pin() ? " · a auto" : ""} · x rst`}
          </text>
        </box>
      </box>
    </box>
  )
}

async function openStatsModal(context: any): Promise<void> {
  const [stats, status] = await Promise.all([
    loadTokenStats(),
    controlCall("/status", "GET", undefined, 2_000),
  ])
  context.ui.dialog.show(() => <StatsDialog context={context} stats={stats} initialStatus={status} />)
  try {
    context.ui.dialog.set({ size: "large" })
  } catch {}
}

async function openStatusModal(context: any, status?: any): Promise<void> {
  const st = status !== undefined ? status : await controlCall("/status", "GET", undefined, 2_000)
  context.ui.dialog.show(() => <StatusDialog context={context} initialStatus={st} />)
  try {
    context.ui.dialog.set({ size: "large" })
  } catch {}
}

let didInitialBoot = false

function PromptBadge(props: {
  context: any
  state: () => "auto" | "offline"
  setState: (next: "auto" | "offline") => void
  onClick: () => void
}) {
  const [hovered, setHovered] = createSignal(false)

  const refresh = async (): Promise<any | null> => {
    let st = await controlCall("/status", "GET", undefined, 1_500)
    if (!st) {
      if (await ensureDaemonRunning()) {
        st = await controlCall("/status", "GET", undefined, 2_000)
      }
    }
    props.setState(st ? "auto" : "offline")
    return st
  }

  onMount(() => {
    if (didInitialBoot) return
    didInitialBoot = true

    let promptedUpdate = false
    const checkUpdate = (st: any) => {
      if (promptedUpdate) return
      const tag = String(st?.update_available || "")
      if (!tag || tag === readSkippedVersion()) return
      promptedUpdate = true
      void promptUpdateDialog(props.context, String(st.version || ""), tag)
    }
    let followup: ReturnType<typeof setTimeout> | undefined
    void (async () => {
      const st = await refresh()
      checkUpdate(st)
      if (!promptedUpdate) {
        // Give the daemon's one-shot startup check a brief moment to finish;
        // never poll or pop up a dialog mid-session afterwards.
        followup = setTimeout(() => {
          void controlCall("/status", "GET", undefined, 1_500).then((next) => {
            if (next) props.setState("auto")
            if (next) checkUpdate(next)
          })
        }, 2_500)
      }
    })()
    onCleanup(() => {
      if (followup) clearTimeout(followup)
    })
  })

  const theme = () => props.context.theme
  const labelColor = () =>
    hovered()
      ? theme().text.base
      : props.state() === "auto"
        ? theme().text.feedback.success.base
        : theme().text.feedback.error.base

  return (
    <box
      flexShrink={0}
      onMouseOver={() => setHovered(true)}
      onMouseOut={() => setHovered(false)}
      onMouseUp={() => props.onClick()}
    >
      <text fg={labelColor()} wrapMode="none">
        {BRAND}
      </text>
    </box>
  )
}

export default {
  id: "unlimitedcode",
  setup(context: any) {
    const [badgeState, setBadgeState] = createSignal<"auto" | "offline">("auto")

    context.ui.slot({
      append: "prompt.footer",
      render() {
        return (
          <PromptBadge
            context={context}
            state={badgeState}
            setState={setBadgeState}
            onClick={() => context.keymap.dispatch("unlimitedcode.menu")}
          />
        )
      },
    })

    context.ui.slot({
      append: "app",
      render() {
        context.keymap.layer(() => ({
          mode: "global",
          commands: [
            {
              id: "unlimitedcode.stats",
              title: `${BRAND} Usage Stats`,
              description: "OpenCode free-tier tokens, speed & top models since install",
              group: BRAND,
              slash: { name: "ngalir-stats", aliases: ["unlimited-stats", "ustats"] },
              palette: true,
              async run() {
                await openStatsModal(context)
              },
            },
            {
              id: "unlimitedcode.menu",
              title: `${BRAND} Controls`,
              description: "Stats, rotate/recycle egress, switch profile (MASQUE/HTTPS), pool details & restart daemon",
              group: BRAND,
              slash: { name: "ngalir", aliases: ["unlimited"] },
              palette: true,
              async run() {
                const status = await controlCall("/status", "GET", undefined, 2_000)
                setBadgeState(status ? "auto" : "offline")
                const cs = campusState()
                const updateTag = String(status?.update_available || "")
                const activeMode = String(status?.egress?.mode || "")
                const httpsActive = activeMode === "http-connect"
                const pin = readManualPin()
                // Pin = pilihan manual terakhir; state watcher bisa tertinggal
                // sampai reconcile berikutnya, jadi pin dipakai lebih dulu.
                const viewProfile = pin?.profile || cs.profile || (httpsActive ? "campus" : "home")
                const campusView = viewProfile.startsWith("campus") || httpsActive
                const prof = !status ? "offline" : viewProfile
                const ip = shortenIPv6(status?.pool?.active_ip || "?")
                const ready = status?.pool?.slots?.filter((s: any) => s.state === "ready").length ?? 0
                const total = status?.pool?.slots?.length ?? 0
                const poolLabel = cs.pool && !cs.pool.stale ? `${cs.pool.healthy}/${cs.pool.total} up` : "pool mati"
                const recycleSlot = nextRecycleSlot(cs)
                const recycleDev = cs.devices.find((d) => d.slot === recycleSlot)

                // Menu sengaja pendek dan hanya berisi data mode yang aktif:
                // home = slot MASQUE, campus = pool usque. Info lengkap ada di
                // "Details" (dialog per mode), tombol manual tetap di bawah.
                const options = [
                  ...(updateTag
                    ? [{ title: `Update ${updateTag}`, value: "update", description: "install release baru" }]
                    : []),
                  {
                    title: "Details",
                    value: "details",
                    description: !status
                      ? "daemon offline"
                      : campusView
                        ? `${poolLabel} · burnt ${cs.burnt}`
                        : `pool ${ready}/${total} · rot ${status.hop?.count ?? 0}`,
                  },
                  {
                    title: "Rotate IP",
                    value: "rotate",
                    description: !status ? "daemon offline" : campusView ? "tutup tunnel · IP baru" : ip,
                  },
                  ...(campusView
                    ? [
                        {
                          title: `Recycle device ${recycleSlot}`,
                          value: "recycle",
                          description: recycleDev?.prefix || "kunci baru · tetap 4 dev",
                        },
                      ]
                    : []),
                  {
                    title: httpsActive ? "Switch to MASQUE" : campusView ? "Retry HTTPS pool" : "Switch to HTTPS",
                    value: httpsActive ? "egress-masque" : "egress-https",
                    description: httpsActive ? "profil home · QUIC" : "profil campus · usque",
                  },
                  ...(pin
                    ? [{ title: "Back to auto", value: "auto", description: `pin ${pin.profile} aktif` }]
                    : []),
                  {
                    title: "Restart daemon",
                    value: "restart",
                    description: "reconnect proxy & pool",
                  },
                  {
                    title: "Stats",
                    value: "stats",
                    description: "free tokens & speed",
                  },
                ]

                const choice = await context.ui.dialog.select({
                  title: `${BRAND} · ${prof}${pin ? " · pin" : ""} · ${CREDIT}`,
                  placeholder: "Pilih aksi",
                  options,
                })

                if (choice === "update" && updateTag) {
                  await doApplyUpdate(context, updateTag)
                  setBadgeState((await isDaemonHealthy()) ? "auto" : "offline")
                } else if (choice === "stats") {
                  await openStatsModal(context)
                } else if (choice === "rotate") {
                  const st = await doRotate(context)
                  setBadgeState(st ? "auto" : "offline")
                } else if (choice === "restart") {
                  const st = await doRestartDaemon(context)
                  setBadgeState(st ? "auto" : "offline")
                } else if (choice === "recycle") {
                  await doRecycleSlot(context, recycleSlot)
                } else if (choice === "auto") {
                  const st = await doSetAuto(context)
                  setBadgeState(st ? "auto" : "offline")
                } else if (choice === "egress-masque" || choice === "egress-https") {
                  const st = await doSwitchEgress(context, choice === "egress-masque" ? "masque" : "http-connect")
                  setBadgeState(st ? "auto" : "offline")
                } else if (choice === "details") {
                  await openStatusModal(context, status)
                }
              },
            },
            {
              id: "unlimitedcode.rotate",
              title: `${BRAND} Rotate Egress`,
              description: "Immediately switch to a fresh IPv6 /64 slot",
              group: BRAND,
              slash: { name: "rotate" },
              palette: true,
              async run() {
                await doRotate(context)
              },
            },
            {
              id: "unlimitedcode.recycle",
              title: `${BRAND} Recycle Device`,
              description: "Enroll a new key on the oldest WARP device (pool stays 4 devices)",
              group: BRAND,
              slash: { name: "recycle" },
              palette: true,
              async run() {
                await doRecycleSlot(context, nextRecycleSlot(campusState()))
              },
            },
            {
              id: "unlimitedcode.auto",
              title: `${BRAND} Auto Profile`,
              description: "Clear the manual pin and follow the current SSID",
              group: BRAND,
              slash: { name: "auto" },
              palette: true,
              async run() {
                await doSetAuto(context)
              },
            },
          ],
        }))
        return null
      },
    })
  },
}

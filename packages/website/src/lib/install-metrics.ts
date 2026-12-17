/**
 * Privacy-respecting install metrics for the curl installer (`/install.sh`).
 *
 * - Every script request is counted with coarse location (Cloudflare `cf`
 *   country/region/city), client type and, when the client reveals it, OS/arch.
 * - Devices are estimated from SHA-256(daily salt, IP, user agent). The salt is
 *   random per UTC day and deleted once the day is over, so stored hashes cannot
 *   be reversed or linked across days. Raw IPs and user agents are never stored.
 * - Completed installs come from one anonymous ping sent by the script after a
 *   successful install: a random install ID kept on the machine, OS, arch,
 *   version and whether it was a new install, update or reinstall.
 */

const DAY_MS = 86_400_000
const MAX_BREAKDOWN_ROWS = 100
const UNKNOWN = 'unknown'

const PLATFORMS = new Set(['linux', 'macos', 'windows', 'android', 'ios'])
const ARCHES = new Set(['x86_64', 'arm64'])
const PING_PLATFORMS = new Set(['linux', 'macos'])
const PING_KINDS = new Set(['new', 'update', 'reinstall'])
const INSTALL_ID = /^[0-9a-f]{32}$/
const VERSION = /^[0-9A-Za-z._+-]{1,32}$/

type CfLocation = { country?: unknown; region?: unknown; city?: unknown }

export type Location = { country: string; region: string; city: string }

export type BreakdownRow = { key: string; count: number }

export type StatsWindow = { from: number; to: number }

export function utcDay(ms: number): string {
  return new Date(ms).toISOString().slice(0, 10)
}

function clean(value: unknown, max = 64): string {
  if (typeof value !== 'string') return UNKNOWN
  const trimmed = value.trim().slice(0, max)
  return trimmed === '' ? UNKNOWN : trimmed
}

/** Coarse location from Cloudflare's request metadata; never the IP itself. */
export function requestLocation(request: Request): Location {
  const cf = (request as Request & { cf?: CfLocation }).cf
  return {
    country: clean(cf?.country ?? request.headers.get('cf-ipcountry'), 8),
    region: clean(cf?.region),
    city: clean(cf?.city),
  }
}

/** Which kind of client fetched the script. */
export function clientKind(userAgent: string): string {
  const ua = userAgent.toLowerCase()
  if (ua === '') return UNKNOWN
  if (/bot|crawl|spider|preview|monitor/.test(ua)) return 'bot'
  if (ua.startsWith('curl/')) return 'curl'
  if (ua.startsWith('wget/')) return 'wget'
  if (ua.startsWith('mozilla/')) return 'browser'
  return 'other'
}

/**
 * OS/arch for a script request: explicit `os`/`arch` query parameters win,
 * then whatever the user agent reveals. Plain curl sends neither, so most
 * requests are `unknown`; completed-install pings carry the real OS/arch.
 */
export function requestPlatform(url: URL, userAgent: string): { os: string; arch: string } {
  const ua = userAgent.toLowerCase()
  let os = UNKNOWN
  const queryOs = url.searchParams.get('os')?.toLowerCase() ?? ''
  if (PLATFORMS.has(queryOs)) os = queryOs
  else if (/android/.test(ua)) os = 'android'
  else if (/iphone|ipad/.test(ua)) os = 'ios'
  else if (/mac os x|macintosh|darwin/.test(ua)) os = 'macos'
  else if (/windows/.test(ua)) os = 'windows'
  else if (/linux/.test(ua)) os = 'linux'

  let arch = UNKNOWN
  const queryArch = url.searchParams.get('arch')?.toLowerCase() ?? ''
  if (ARCHES.has(queryArch)) arch = queryArch
  else if (/x86_64|x64|amd64|win64/.test(ua)) arch = 'x86_64'
  else if (/arm64|aarch64/.test(ua)) arch = 'arm64'
  return { os, arch }
}

async function sha256Hex(text: string): Promise<string> {
  const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(text))
  return Array.from(new Uint8Array(digest), (b) => b.toString(16).padStart(2, '0')).join('')
}

function randomHex(bytes: number): string {
  return Array.from(crypto.getRandomValues(new Uint8Array(bytes)), (b) => b.toString(16).padStart(2, '0')).join('')
}

async function dailySalt(db: D1Database, day: string): Promise<string> {
  const [, , row] = await db.batch<{ salt: string }>([
    // Today's salt is the only one ever needed; drop older ones so past hashes
    // can no longer be recomputed from an IP.
    db.prepare('DELETE FROM install_daily_salts WHERE day < ?').bind(day),
    db.prepare('INSERT OR IGNORE INTO install_daily_salts (day, salt) VALUES (?, ?)').bind(day, randomHex(32)),
    db.prepare('SELECT salt FROM install_daily_salts WHERE day = ?').bind(day),
  ])
  const salt = row?.results[0]?.salt
  if (!salt) throw new Error('install metrics: missing daily salt')
  return salt
}

/** Count one `/install.sh` request. */
export async function recordScriptRequest(db: D1Database, request: Request, now = Date.now()): Promise<void> {
  const day = utcDay(now)
  const userAgent = request.headers.get('user-agent') ?? ''
  const ip = request.headers.get('cf-connecting-ip') ?? request.headers.get('x-real-ip') ?? UNKNOWN
  const salt = await dailySalt(db, day)
  const device = (await sha256Hex(`${salt}\n${ip}\n${userAgent}`)).slice(0, 32)
  const { os, arch } = requestPlatform(new URL(request.url), userAgent)
  const loc = requestLocation(request)
  await db
    .prepare(
      'INSERT INTO install_script_requests (ts, day, device, client, os, arch, country, region, city) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
    )
    .bind(now, day, device, clientKind(userAgent), os, arch, loc.country, loc.region, loc.city)
    .run()
}

export type InstallPing = { installId: string; kind: string; os: string; arch: string; version: string }

/** Validate a completion ping body (`application/x-www-form-urlencoded`). */
export function parseInstallPing(body: string): InstallPing | null {
  const params = new URLSearchParams(body)
  const installId = params.get('id') ?? ''
  const kind = params.get('kind') ?? ''
  const os = params.get('os') ?? ''
  const arch = params.get('arch') ?? ''
  const version = (params.get('version') ?? '').replace(/^v/, '')
  if (!INSTALL_ID.test(installId) || !PING_KINDS.has(kind) || !PING_PLATFORMS.has(os) || !ARCHES.has(arch) || !VERSION.test(version)) {
    return null
  }
  return { installId, kind, os, arch, version }
}

/** Store one completed-install ping. */
export async function recordInstallPing(db: D1Database, request: Request, ping: InstallPing, now = Date.now()): Promise<void> {
  const loc = requestLocation(request)
  await db
    .prepare(
      'INSERT INTO install_completions (ts, install_id, kind, os, arch, version, country, region, city) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
    )
    .bind(now, ping.installId, ping.kind, ping.os, ping.arch, ping.version, loc.country, loc.region, loc.city)
    .run()
}

function parseInstant(value: string): number | null {
  const ms = Date.parse(/^\d{4}-\d{2}-\d{2}$/.test(value) ? `${value}T00:00:00Z` : value)
  return Number.isFinite(ms) ? ms : null
}

/**
 * Resolve the query window. `day=yesterday|today|YYYY-MM-DD` selects one UTC
 * day; otherwise `from` (required) and `to` (exclusive, default now) take an
 * ISO date or timestamp.
 */
export function parseWindow(url: URL, now = Date.now()): StatsWindow | string {
  const day = url.searchParams.get('day')
  if (day != null) {
    const today = Date.parse(`${utcDay(now)}T00:00:00Z`)
    const start = day === 'today' ? today : day === 'yesterday' ? today - DAY_MS : /^\d{4}-\d{2}-\d{2}$/.test(day) ? parseInstant(day) : null
    if (start == null) return 'day must be today, yesterday or YYYY-MM-DD'
    return { from: start, to: start + DAY_MS }
  }
  const fromParam = url.searchParams.get('from')
  if (fromParam == null) return 'pass day=yesterday|today|YYYY-MM-DD, or from=<ISO date/time>[&to=<ISO date/time>]'
  const from = parseInstant(fromParam)
  const toParam = url.searchParams.get('to')
  const to = toParam == null ? now : parseInstant(toParam)
  if (from == null || to == null || to <= from) return 'from/to must be ISO dates or timestamps with from < to'
  return { from, to }
}

const LOCATION_KEYS = {
  country: 'country',
  region: "country || ' / ' || region",
  city: "country || ' / ' || region || ' / ' || city",
} as const

async function total(db: D1Database, sql: string, window: StatsWindow): Promise<number> {
  const row = await db.prepare(sql).bind(window.from, window.to).first<{ n: number }>()
  return row?.n ?? 0
}

async function breakdown(db: D1Database, sql: string, window: StatsWindow): Promise<BreakdownRow[]> {
  const { results } = await db.prepare(sql).bind(window.from, window.to).all<BreakdownRow>()
  return results
}

function requestBreakdowns(db: D1Database, window: StatsWindow, countExpr: string) {
  const keys: Record<string, string> = { ...LOCATION_KEYS, os: 'os', arch: 'arch', client: 'client' }
  return Promise.all(
    Object.entries(keys).map(async ([name, expr]) => [
      `by_${name}`,
      await breakdown(
        db,
        `SELECT ${expr} AS key, ${countExpr} AS count FROM install_script_requests WHERE ts >= ? AND ts < ? GROUP BY key ORDER BY count DESC, key LIMIT ${MAX_BREAKDOWN_ROWS}`,
        window,
      ),
    ] as const),
  ).then(Object.fromEntries)
}

// An install counts once, in the window of its first completion ping.
const FIRST_COMPLETIONS = `install_completions c JOIN (SELECT MIN(id) AS id FROM install_completions GROUP BY install_id) f ON c.id = f.id WHERE c.ts >= ? AND c.ts < ?`

function completionBreakdowns(db: D1Database, window: StatsWindow) {
  const keys: Record<string, string> = { ...LOCATION_KEYS, os: 'os', arch: 'arch', version: 'version' }
  return Promise.all(
    Object.entries(keys).map(async ([name, expr]) => [
      `by_${name}`,
      await breakdown(
        db,
        `SELECT ${expr.replace(/\b(country|region|city)\b/g, 'c.$1')} AS key, COUNT(*) AS count FROM ${FIRST_COMPLETIONS} GROUP BY key ORDER BY count DESC, key LIMIT ${MAX_BREAKDOWN_ROWS}`,
        window,
      ),
    ] as const),
  ).then(Object.fromEntries)
}

/** Labelled totals and breakdowns for one time window. */
export async function installStats(db: D1Database, window: StatsWindow) {
  // Devices are distinct per UTC day (the salt rotates daily), so multi-day
  // windows sum each day's distinct devices.
  const deviceCount = 'COUNT(DISTINCT day || device)'
  const [requests, requestsBy, devices, devicesBy, installs, installsBy, pings, pingInstalls, pingsByKind] = await Promise.all([
    total(db, 'SELECT COUNT(*) AS n FROM install_script_requests WHERE ts >= ? AND ts < ?', window),
    requestBreakdowns(db, window, 'COUNT(*)'),
    total(db, `SELECT ${deviceCount} AS n FROM install_script_requests WHERE ts >= ? AND ts < ?`, window),
    requestBreakdowns(db, window, deviceCount),
    total(db, `SELECT COUNT(*) AS n FROM ${FIRST_COMPLETIONS}`, window),
    completionBreakdowns(db, window),
    total(db, 'SELECT COUNT(*) AS n FROM install_completions WHERE ts >= ? AND ts < ?', window),
    total(db, 'SELECT COUNT(DISTINCT install_id) AS n FROM install_completions WHERE ts >= ? AND ts < ?', window),
    breakdown(
      db,
      'SELECT kind AS key, COUNT(*) AS count FROM install_completions WHERE ts >= ? AND ts < ? GROUP BY key ORDER BY count DESC, key',
      window,
    ),
  ])
  return {
    window: { from: new Date(window.from).toISOString(), to: new Date(window.to).toISOString(), to_is_exclusive: true },
    script_requests: {
      label: 'Install-script requests: every GET of /install.sh, including repeats, bots and CI',
      total: requests,
      note: 'Plain curl does not reveal OS or arch, so most requests show os/arch "unknown"; see completed_installs for real OS/arch.',
      ...requestsBy,
    },
    estimated_unique_devices: {
      label: 'Estimated unique devices fetching /install.sh: distinct daily-salted hashes of IP + user agent, counted per UTC day and summed across days',
      total: devices,
      ...devicesBy,
    },
    completed_installs: {
      label: 'Completed installs: distinct random install IDs whose first successful-install ping falls in this window (reinstalls and updates of the same machine are not counted again; users who opt out are not counted)',
      total: installs,
      ...installsBy,
    },
    completion_pings: {
      label: 'Successful-install pings in this window, including updates and reinstalls',
      total: pings,
      distinct_install_ids: pingInstalls,
      by_kind: pingsByKind,
    },
  }
}

async function digest(text: string): Promise<Uint8Array> {
  return new Uint8Array(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(text)))
}

/** Constant-time check of `Authorization: Bearer <token>`. */
export async function isAuthorized(request: Request, token: string | undefined): Promise<boolean> {
  if (!token) return false
  const header = request.headers.get('authorization') ?? ''
  const presented = header.startsWith('Bearer ') ? header.slice(7) : ''
  const [a, b] = await Promise.all([digest(presented), digest(token)])
  let diff = 0
  for (let i = 0; i < a.length; i++) diff |= a[i]! ^ b[i]!
  return diff === 0 && presented.length > 0
}

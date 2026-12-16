export const defaults = {
  MAX_TTL_SECONDS: '86400',
  MAX_FILE_BYTES: '26214400',
  MAX_LINK_BYTES: '52428800',
  MAX_FILES: '1000',
  DEVICE_LINKS: '20',
  DEVICE_BYTES: '262144000',
  IP_LINKS: '60',
  IP_NEW_DEVICES: '5',
  PENDING_TTL_SECONDS: '3600',
  TEXT_PREVIEW_BYTES: '1048576',
  SCAN_BYTES: '2097152',
  SCAN_FILES: '200',
  REPORT_AUTO_DISABLE_THRESHOLD: '3',
  MAX_UPDATES: '50',
  // Hard cap on a free link's lifetime from its first publish; updates refresh expiry up to it.
  MAX_LIFETIME_SECONDS: '604800',
}

export interface Env extends Record<keyof typeof defaults, string> {
  DB: D1Database
  BUCKET: R2Bucket
  ADMIN_TOKEN: string
  IP_HASH_SALT: string
  REPORT_WEBHOOK_URL?: string
  ROOT_DOMAIN: string
  PUBLIC_SCHEME: string
}

export function limit(env: Env, name: keyof typeof defaults) {
  const n = Number(env[name] ?? defaults[name])
  if (!Number.isSafeInteger(n) || n < 1) throw new Error('Invalid limit ' + name)
  return n
}

export interface Link {
  slug: string
  kind: 'file' | 'site'
  title: string | null
  device_id: string
  status: 'pending' | 'active' | 'disabled' | 'deleted' | 'expired'
  storage_prefix: string
  primary_path: string | null
  file_count: number
  total_bytes: number
  created_at: number
  expires_at: number
  activated_at: number | null
  plan: string
  hide_badge: number
}

export interface Asset {
  path: string
  size: number
  sha256: string
  content_type: string
}

export const origin = (env: Env, slug?: string) =>
  `${env.PUBLIC_SCHEME}://${slug ? slug + '.' : ''}${env.ROOT_DOMAIN}`
export const reportUrl = (env: Env, slug: string) =>
  origin(env) + '/report?link=' + encodeURIComponent(slug)

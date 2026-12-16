const statuses = {
  invalid_request: 400,
  unauthorized: 401,
  forbidden: 403,
  not_found: 404,
  conflict: 409,
  gone: 410,
  // A free link past MAX_LIFETIME_SECONDS keeps serving until it expires but can't be updated.
  lifetime_exceeded: 410,
  too_large: 413,
  content_policy: 422,
  name_not_allowed: 422,
  rate_limited: 429,
  quota_exceeded: 429,
  blocked: 403,
  disabled: 451,
  internal: 500,
}

export function fail(code: keyof typeof statuses, message: string, retry_after_seconds?: number): never {
  throw Response.json({ error: { code, message, retry_after_seconds } }, { status: statuses[code] })
}

export function invalid(message = 'Invalid request.'): never {
  fail('invalid_request', message)
}

export async function json(req: Request): Promise<Record<string, unknown>> {
  const body = await req.json().catch(() => invalid('Expected JSON.'))
  if (!body || typeof body !== 'object' || Array.isArray(body)) invalid()
  return body as Record<string, unknown>
}

export function optionalText(value: unknown, max: number) {
  if (value === undefined) return null
  if (typeof value !== 'string' || [...value].length > max) invalid()
  return value
}

/// This browser's sign-in, which only the gateway can see: the page learns that
/// it is over from a 401 (docs/web-sign-in.md).

let leaving = false
let renewal: Promise<boolean> | null = null

const post = (path: string) => fetch(path, {
  method: 'POST',
  credentials: 'same-origin',
  headers: { 'content-type': 'application/json' },
  body: '{}',
})

export function toLogin(): void {
  leaving = true
  window.location.replace('/login')
}

/// The session is over. A browser that is kept signed in gets a new one and
/// stays on the page (true); any other goes to the login page.
export function renewSession(leave: () => void = toLogin): Promise<boolean> {
  if (leaving) return Promise.resolve(false)
  renewal ??= (async () => {
    try {
      const response = await post('/auth/signin/resume')
      // A gateway that can't answer now may well do so later.
      if (response.status >= 500 || response.status === 429) return false
      if (response.ok && (await response.json()).signed_in === true) return true
    } catch {
      return false
    }
    leave()
    return false
  })().finally(() => { renewal = null })
  return renewal
}

/// Why a WebSocket was refused: the browser doesn't say, so ask over HTTP.
export async function checkSession(leave?: () => void): Promise<boolean> {
  try {
    const response = await fetch('/api/status', { credentials: 'same-origin', cache: 'no-store' })
    return response.status === 401 ? await renewSession(leave) : false
  } catch {
    return false
  }
}

/// Ends the session, and the access of a browser that was approved. Throws when
/// the gateway didn't do it.
export async function signOut(leave: () => void = toLogin): Promise<void> {
  const response = await post('/auth/signout')
  if (!response.ok) throw new Error(`sign out failed (${response.status})`)
  leave()
}

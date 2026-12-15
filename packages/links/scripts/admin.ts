const args = process.argv.slice(2)
if (args[0] === '--') args.shift()
const [command, target, flag, reason] = args
const token = process.env.ADMIN_TOKEN
const base = process.env.VERDE_LINKS_URL
if (!token || !base) throw new Error('Set ADMIN_TOKEN and VERDE_LINKS_URL.')
const url = new URL(base)
if (url.protocol !== 'https:' && !['localhost', '127.0.0.1', '[::1]'].includes(url.hostname))
  throw new Error('Use HTTPS outside local development.')

let path: string
let body: string | undefined
if (command === 'reports' && !target) {
  path = '/reports?status=open'
} else if (command === 'block-device' && /^dev_[0-9a-f]{32}$/.test(target) && !flag) {
  path = '/devices/' + target + '/block'
} else if (
  /^[abcdefghijkmnpqrstuvwxyz23456789]{10}$/.test(target) &&
  ((command === 'enable' && !flag) ||
    (command === 'disable' && flag === '--reason' && reason && args.length === 4))
) {
  path = '/links/' + target + '/' + command
  if (reason) body = JSON.stringify({ reason })
} else {
  throw new Error(
    'Usage: bun run admin -- reports | disable SLUG --reason REASON | enable SLUG | block-device DEVICE_ID',
  )
}

const response = await fetch(url.origin + '/api/v1/admin' + path, {
  method: command === 'reports' ? 'GET' : 'POST',
  headers: { Authorization: 'Bearer ' + token, 'Content-Type': 'application/json' },
  body,
  redirect: 'error',
  signal: AbortSignal.timeout(15000),
})
console.log(JSON.stringify(await response.json(), null, 2))
if (!response.ok) process.exitCode = 1
export {}

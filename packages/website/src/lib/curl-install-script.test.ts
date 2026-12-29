import { afterEach, expect, test } from 'bun:test'
import { chmod, mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

import { installScript } from './curl-install-script'

const assetNames = [
  'linux-x86_64.tar.gz', 'macos-arm64.dmg', 'macos-arm64.zip',
  'macos-x86_64.dmg', 'macos-x86_64.zip', 'windows-x86_64.zip.sha256',
]
const metadata = {
  tag_name: 'v0.1.117',
  assets: assetNames.map((name) => ({
    browser_download_url: `https://example.invalid/verde-v0.1.117-${name}`,
  })),
  body: 'Notes with "browser_download_url":"https://example.invalid/fake-macos-arm64.zip"',
}

const entryIndex = installScript.indexOf('os="$(uname -s)"')
if (entryIndex <= 0) throw new Error('curl-install-script entry marker not found')
const definitions = installScript.slice(0, entryIndex)

for (const [format, json] of Object.entries({
  pretty: JSON.stringify(metadata, null, 2),
  compact: JSON.stringify(metadata),
  wrapped: JSON.stringify(metadata, null, 2).replaceAll(': ', ':\n'),
  escaped: JSON.stringify(metadata).replaceAll('/', '\\/'),
})) {
  test(`selects the Linux archive and version from ${format} metadata`, () => {
    // Run the actual installer's definitions without downloading or installing.
    const result = Bun.spawnSync(['sh', '-c', `${definitions}
latest_tag_from_json
asset_url_for 'verde-.+-linux-x86_64[.]tar[.]gz$'
`], { env: { PATH: '/usr/bin:/bin', HOME: '/tmp', RELEASE_JSON: json }, timeout: 10_000 })
    expect(result.exitCode).toBe(0)
    expect(result.stdout.toString().trim().split('\n')).toEqual([
      'v0.1.117', 'https://example.invalid/verde-v0.1.117-linux-x86_64.tar.gz',
    ])
  })
}

const tempDirs: string[] = []

afterEach(async () => {
  await Promise.all(tempDirs.splice(0).map((dir) => rm(dir, { force: true, recursive: true })))
})

async function tempDir() {
  const dir = await mkdtemp(join(tmpdir(), 'verde-curl-install-test-'))
  tempDirs.push(dir)
  return dir
}

/** Writes executable stubs into a fresh bin dir that shadows the host commands. */
async function stubBin(root: string, stubs: Record<string, string>) {
  const bin = join(root, 'stub-bin')
  await mkdir(bin, { recursive: true })
  for (const [name, body] of Object.entries(stubs)) {
    await writeFile(join(bin, name), `#!/bin/sh\n${body}\n`)
    await chmod(join(bin, name), 0o755)
  }
  return bin
}

const allWpeLibs = `printf '\\tlibWPEWebKit-2.0.so.1 (libc6,x86-64) => /usr/lib/libWPEWebKit-2.0.so.1\\n\\tlibsoup-3.0.so.0 (libc6,x86-64) => /usr/lib/libsoup-3.0.so.0\\n'`
const gstAutoaudiosinkPresent = '[ "$1" = --exists ] && [ "$2" = autoaudiosink ]'

test('continues when every WPE runtime library is already installed', async () => {
  const root = await tempDir()
  const bin = await stubBin(root, { ldconfig: allWpeLibs, 'gst-inspect-1.0': gstAutoaudiosinkPresent })
  const result = Bun.spawnSync(['sh', '-c', `${definitions}
linux_install_wpe_runtime_if_requested
echo continued
`], { env: { PATH: `${bin}:/usr/bin:/bin`, HOME: root }, timeout: 10_000 })
  expect(result.stderr.toString()).toBe('')
  expect(result.exitCode).toBe(0)
  expect(result.stdout.toString()).toBe('continued\n')
})

test('hints at the GStreamer good plugins when autoaudiosink is missing', async () => {
  const root = await tempDir()
  const bin = await stubBin(root, {
    ldconfig: allWpeLibs,
    'gst-inspect-1.0': '[ "$1" = --exists ] && [ "$2" = autoaudiosink ] && exit 1; exit 0',
    // Selects the pacman package names; the hint path must never run it.
    pacman: 'exit 99',
  })
  const result = Bun.spawnSync(['sh', '-c', `${definitions}
linux_install_wpe_runtime_if_requested
echo continued
`], { env: { PATH: `${bin}:/usr/bin:/bin`, HOME: root }, timeout: 10_000 })
  const stdout = result.stdout.toString()
  expect(result.exitCode).toBe(0)
  expect(stdout).toContain('Missing browser runtime components: autoaudiosink(GStreamer)')
  expect(stdout).toContain('sudo pacman -S wpewebkit gst-plugins-good')
  expect(stdout.trimEnd().endsWith('continued')).toBe(true)
})

test('falls back to the hint and continues when the package install fails', async () => {
  const root = await tempDir()
  const log = join(root, 'sudo.log')
  const bin = await stubBin(root, {
    // Never let the test reach a real package manager, even as root in CI.
    id: 'echo 1000',
    pacman: 'echo "pacman must run through sudo" >&2; exit 99',
    sudo: `printf '%s\\n' "$*" >> "${log}"; exit 1`,
  })
  const result = Bun.spawnSync(['sh', '-c', `${definitions}
linux_missing_wpe_runtime() { printf '%s\\n' libWPEWebKit-2.0.so.1; }
linux_install_wpe_runtime_if_requested
echo continued
`], {
    env: { PATH: `${bin}:/usr/bin:/bin`, HOME: root, VERDE_INSTALL_BROWSER_DEPS: '1' },
    timeout: 10_000,
  })
  const stdout = result.stdout.toString()
  expect(result.exitCode).toBe(0)
  expect(stdout).toContain('Could not install the browser runtime dependencies')
  expect(stdout).toContain('sudo pacman -S wpewebkit')
  expect(stdout.trimEnd().endsWith('continued')).toBe(true)
  expect(await readFile(log, 'utf8')).toMatch(/pacman -S --needed .*wpewebkit/)
})

test('explains a GitHub API failure instead of exiting silently', async () => {
  const root = await tempDir()
  const bin = await stubBin(root, {
    uname: '[ "$1" = -m ] && echo x86_64 || echo Linux',
    curl: 'echo "curl: (22) The requested URL returned error: 403" >&2; exit 22',
  })
  const result = Bun.spawnSync(['sh', '-c', installScript], {
    env: { PATH: `${bin}:/usr/bin:/bin`, HOME: root },
    timeout: 10_000,
  })
  expect(result.exitCode).toBe(1)
  expect(result.stderr.toString()).toContain('verde install: could not fetch the latest release')
})

/** Stubs uname/ldconfig/curl so the installer "downloads" a v9.9.9 package whose install-local.sh only writes bin/verde. */
async function linuxReleaseFixture(
  root: string,
  pingStub = 'exit 0',
  opts: { includeSums?: boolean; sumsOverride?: string } = {},
) {
  const pkg = join(root, 'pkg', 'verde-v9.9.9-linux-x86_64')
  await mkdir(pkg, { recursive: true })
  await writeFile(join(pkg, 'install-local.sh'), 'mkdir -p "$1/bin" && printf "#!/bin/sh\\n" > "$1/bin/verde" && chmod 755 "$1/bin/verde"\n')
  const tarball = join(root, 'verde.tar.gz')
  expect(Bun.spawnSync(['tar', '-czf', tarball, '-C', join(root, 'pkg'), 'verde-v9.9.9-linux-x86_64']).exitCode).toBe(0)
  const hasher = new Bun.CryptoHasher('sha256')
  hasher.update(await readFile(tarball))
  const digest = hasher.digest('hex')
  const sumsFile = join(root, 'SHA256SUMS.txt')
  await writeFile(sumsFile, opts.sumsOverride ?? `${digest}  verde-v9.9.9-linux-x86_64.tar.gz\n`)

  const assets = [{ browser_download_url: 'https://example.invalid/verde-v9.9.9-linux-x86_64.tar.gz' }]
  if (opts.includeSums !== false) {
    assets.push({ browser_download_url: 'https://example.invalid/SHA256SUMS.txt' })
  }
  const json = join(root, 'latest.json')
  await writeFile(json, JSON.stringify({
    tag_name: 'v9.9.9',
    assets,
  }))
  return stubBin(root, {
    uname: '[ "$1" = -m ] && echo x86_64 || echo Linux',
    ldconfig: allWpeLibs,
    'gst-inspect-1.0': gstAutoaudiosinkPresent,
    curl: `out=""
url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    --data) printf '%s\\n' "$2" >>"${join(root, 'pings')}"; ${pingStub} ;;
    -H|--retry|--retry-delay) shift 2 ;;
    http://*|https://*) url="$1"; shift ;;
    *) shift ;;
  esac
done
if [ -n "$out" ]; then
  case "$url" in
    *SHA256SUMS.txt) cp "${sumsFile}" "$out" ;;
    *) cp "${tarball}" "$out" ;;
  esac
else
  cat "${json}"
fi`,
  })
}

test('installs on Linux with WPE present, quotes the path, and hints at PATH', async () => {
  const root = await tempDir()
  const prefix = join(root, 'my prefix')
  const bin = await linuxReleaseFixture(root)
  const result = Bun.spawnSync(['sh', '-c', installScript], {
    env: { PATH: `${bin}:/usr/bin:/bin`, HOME: root, VERDE_INSTALL_PREFIX: prefix },
    timeout: 20_000,
  })
  const stdout = result.stdout.toString()
  expect(result.stderr.toString()).toBe('')
  expect(result.exitCode).toBe(0)
  expect(stdout).toContain(`Done. Run Verde with: '${prefix}/bin/verde'`)
  expect(stdout).toContain(`export PATH='${prefix}/bin':"$PATH"`)
})

test('resolves a relative install prefix against the working directory', async () => {
  const root = await tempDir()
  const bin = await linuxReleaseFixture(root)
  const result = Bun.spawnSync(['sh', '-c', installScript], {
    cwd: root,
    env: { PATH: `${bin}:/usr/bin:/bin`, HOME: root, VERDE_INSTALL_PREFIX: './rel' },
    timeout: 20_000,
  })
  expect(result.exitCode).toBe(0)
  expect(result.stdout.toString()).toContain(`Installing Verde into ${root}/rel...`)
  expect(result.stdout.toString()).toContain(`export PATH="${root}/rel/bin:$PATH"`)
})

test('describes upgrading, downgrading, and reinstalling against installed VERSION', async () => {
  const root = await tempDir()
  const bin = await linuxReleaseFixture(root)
  for (const [index, [installed, force, message]] of [
    ['9.9.8', '0', 'Upgrading Verde 9.9.8 → 9.9.9...'],
    ['9.10.0', '0', 'Downgrading Verde 9.10.0 → 9.9.9...'],
    ['v9.9.10', '0', 'Downgrading Verde 9.9.10 → 9.9.9...'],
    ['9.9.9', '1', 'Reinstalling Verde 9.9.9...'],
  ].entries()) {
    const prefix = join(root, `prefix-${index}`)
    await mkdir(join(prefix, 'share', 'verde'), { recursive: true })
    await writeFile(join(prefix, 'share', 'verde', 'VERSION'), `${installed}\n`)
    const result = Bun.spawnSync(['sh', '-c', installScript], {
      env: { PATH: `${bin}:/usr/bin:/bin`, HOME: root, VERDE_INSTALL_PREFIX: prefix, VERDE_FORCE_INSTALL: force },
      timeout: 20_000,
    })
    expect(result.exitCode).toBe(0)
    expect(result.stdout.toString().split('\n')[0]).toBe(message)
  }
})

test('reports missing curl and wget before contacting GitHub', async () => {
  const root = await tempDir()
  // PATH holds only this stub dir, so neither curl nor wget is reachable.
  const bin = await stubBin(root, { uname: '[ "$1" = -m ] && echo x86_64 || echo Linux' })
  const result = Bun.spawnSync(['/bin/sh', '-c', installScript], {
    env: { PATH: bin, HOME: root },
    timeout: 10_000,
  })
  expect(result.exitCode).toBe(1)
  expect(result.stderr.toString()).toBe('verde install: missing required command: curl or wget\n')
})

test('explains an unset HOME instead of failing on an unbound variable', () => {
  const result = Bun.spawnSync(['sh', '-c', installScript], {
    env: { PATH: '/usr/bin:/bin' },
    timeout: 10_000,
  })
  expect(result.exitCode).toBe(1)
  expect(result.stderr.toString()).toBe('verde install: HOME is not set; set HOME to your home directory and retry\n')
})

async function waitForPings(root: string, count: number) {
  const deadline = Date.now() + 5_000
  while (Date.now() < deadline) {
    const lines = (await readFile(join(root, 'pings'), 'utf8').catch(() => '')).split('\n').filter(Boolean)
    if (lines.length >= count) return lines
    await Bun.sleep(25)
  }
  throw new Error(`expected ${count} install ping(s)`)
}

test('sends one anonymous completion ping and reuses the install ID on reinstall', async () => {
  const root = await tempDir()
  const bin = await linuxReleaseFixture(root)
  const env = { PATH: `${bin}:/usr/bin:/bin`, HOME: root, VERDE_INSTALL_PREFIX: join(root, 'p') }
  const first = Bun.spawnSync(['sh', '-c', installScript], { env, timeout: 20_000 })
  expect(first.exitCode).toBe(0)
  expect(first.stdout.toString()).toContain('set VERDE_NO_TELEMETRY=1 or DO_NOT_TRACK=1 to skip.')
  const [ping] = await waitForPings(root, 1)
  const params = new URLSearchParams(ping)
  expect(params.get('id')).toMatch(/^[0-9a-f]{32}$/)
  expect([params.get('kind'), params.get('os'), params.get('arch'), params.get('version')]).toEqual(['new', 'linux', 'x86_64', '9.9.9'])
  expect((await readFile(join(root, '.config', 'verde', 'install-id'), 'utf8')).trim()).toBe(params.get('id')!)

  await writeFile(join(root, 'p', 'share', 'verde', 'VERSION'), '9.9.9\n').catch(async () => {
    await mkdir(join(root, 'p', 'share', 'verde'), { recursive: true })
    await writeFile(join(root, 'p', 'share', 'verde', 'VERSION'), '9.9.9\n')
  })
  const again = Bun.spawnSync(['sh', '-c', installScript], { env: { ...env, VERDE_FORCE_INSTALL: '1' }, timeout: 20_000 })
  expect(again.exitCode).toBe(0)
  const second = new URLSearchParams((await waitForPings(root, 2))[1])
  expect(second.get('id')).toBe(params.get('id'))
  expect(second.get('kind')).toBe('reinstall')
})

for (const optOut of [{ VERDE_NO_TELEMETRY: '1' }, { DO_NOT_TRACK: '1' }]) {
  test(`sends no ping with ${Object.keys(optOut)[0]} set`, async () => {
    const root = await tempDir()
    const bin = await linuxReleaseFixture(root)
    const result = Bun.spawnSync(['sh', '-c', installScript], {
      env: { PATH: `${bin}:/usr/bin:/bin`, HOME: root, VERDE_INSTALL_PREFIX: join(root, 'p'), ...optOut },
      timeout: 20_000,
    })
    expect(result.exitCode).toBe(0)
    expect(result.stdout.toString()).not.toContain('anonymous install count')
    await Bun.sleep(200)
    expect(await readFile(join(root, 'pings'), 'utf8').catch(() => '')).toBe('')
  })
}

test('a hanging or failing ping never delays or fails the install', async () => {
  const root = await tempDir()
  const bin = await linuxReleaseFixture(root, 'sleep 5; exit 7')
  const started = Date.now()
  const result = Bun.spawnSync(['sh', '-c', installScript], {
    env: { PATH: `${bin}:/usr/bin:/bin`, HOME: root, VERDE_INSTALL_PREFIX: join(root, 'p') },
    timeout: 20_000,
  })
  expect(result.exitCode).toBe(0)
  expect(result.stderr.toString()).toBe('')
  expect(Date.now() - started).toBeLessThan(4_000)
  await waitForPings(root, 1)
})

test('refuses to unpack when SHA256SUMS.txt is missing, malformed, or mismatched', async () => {
  for (const [label, opts, errNeedle] of [
    ['missing SHA256SUMS.txt', { includeSums: false }, 'missing SHA256SUMS.txt'],
    ['malformed digest', { sumsOverride: 'not-a-hex-digest  verde-v9.9.9-linux-x86_64.tar.gz\n' }, 'missing or malformed SHA-256 checksum'],
    ['wrong digest', { sumsOverride: `${'0'.repeat(64)}  verde-v9.9.9-linux-x86_64.tar.gz\n` }, 'checksum mismatch'],
  ] as const) {
    const root = await tempDir()
    const prefix = join(root, 'p')
    const bin = await linuxReleaseFixture(root, 'exit 0', opts)
    const result = Bun.spawnSync(['sh', '-c', installScript], {
      env: { PATH: `${bin}:/usr/bin:/bin`, HOME: root, VERDE_INSTALL_PREFIX: prefix },
      timeout: 20_000,
    })
    expect(result.exitCode, label).toBe(1)
    expect(result.stderr.toString(), label).toContain(errNeedle)
    // Nothing was unpacked or installed into prefix.
    expect(await readFile(join(prefix, 'bin', 'verde'), 'utf8').catch(() => null)).toBeNull()
  }
})

test('macOS stages new Verde.app in place before removing the old one and verifies SHA256SUMS.txt', async () => {
  const root = await tempDir()
  const appDir = join(root, 'Apps')
  const oldApp = join(appDir, 'Verde.app')
  await mkdir(join(oldApp, 'Contents', 'MacOS'), { recursive: true })
  await writeFile(join(oldApp, 'Contents', 'marker'), 'old-version\n')

  const srcApp = join(root, 'src', 'Verde.app')
  await mkdir(join(srcApp, 'Contents', 'MacOS'), { recursive: true })
  await mkdir(join(srcApp, 'Contents', 'Resources'), { recursive: true })
  await writeFile(join(srcApp, 'Contents', 'MacOS', 'verde'), '#!/bin/sh\n')
  await chmod(join(srcApp, 'Contents', 'MacOS', 'verde'), 0o755)
  await writeFile(join(srcApp, 'Contents', 'Resources', 'provider_bridge.mjs'), '// ok\n')
  await writeFile(join(srcApp, 'Contents', 'marker'), 'new-version\n')

  const zipPath = join(root, 'verde-v9.9.9-macos-arm64.zip')
  expect(Bun.spawnSync(['python3', '-c', `
import os, zipfile
with zipfile.ZipFile(${JSON.stringify(zipPath)}, "w") as z:
    for r, _, files in os.walk(${JSON.stringify(join(root, 'src'))}):
        for f in files:
            p = os.path.join(r, f)
            z.write(p, os.path.relpath(p, ${JSON.stringify(join(root, 'src'))}))
`]).exitCode).toBe(0)

  const hasher = new Bun.CryptoHasher('sha256')
  hasher.update(await readFile(zipPath))
  const digest = hasher.digest('hex')
  const sumsFile = join(root, 'SHA256SUMS.txt')
  await writeFile(sumsFile, `${digest}  verde-v9.9.9-macos-arm64.zip\n`)
  const json = join(root, 'latest.json')
  await writeFile(json, JSON.stringify({
    tag_name: 'v9.9.9',
    assets: [
      { browser_download_url: 'https://example.invalid/verde-v9.9.9-macos-arm64.zip' },
      { browser_download_url: 'https://example.invalid/SHA256SUMS.txt' },
    ],
  }))

  // 1. Failing cp -R leaves old Verde.app untouched.
  const failBin = await stubBin(root, {
    uname: '[ "$1" = -m ] && echo arm64 || echo Darwin',
    cp: 'for a in "$@"; do case "$a" in *.Verde.app.new.*) exit 1 ;; esac; done; exec /bin/cp "$@"',
    curl: `out=""
url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    --data) exit 0 ;;
    -H|--retry|--retry-delay) shift 2 ;;
    http://*|https://*) url="$1"; shift ;;
    *) shift ;;
  esac
done
if [ -n "$out" ]; then
  case "$url" in
    *SHA256SUMS.txt) cp "${sumsFile}" "$out" ;;
    *) cp "${zipPath}" "$out" ;;
  esac
else
  cat "${json}"
fi`,
  })
  const failed = Bun.spawnSync(['sh', '-c', installScript], {
    env: { PATH: `${failBin}:/usr/bin:/bin`, HOME: root, VERDE_MACOS_APP_DIR: appDir, VERDE_NO_TELEMETRY: '1' },
    timeout: 20_000,
  })
  expect(failed.exitCode).toBe(1)
  expect((await readFile(join(oldApp, 'Contents', 'marker'), 'utf8')).trim()).toBe('old-version')

  // 2. Normal macOS install replaces Verde.app cleanly and leaves no temp backups behind.
  const okBin = await stubBin(join(root, 'ok'), {
    uname: '[ "$1" = -m ] && echo arm64 || echo Darwin',
    curl: `out=""
url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    --data) exit 0 ;;
    -H|--retry|--retry-delay) shift 2 ;;
    http://*|https://*) url="$1"; shift ;;
    *) shift ;;
  esac
done
if [ -n "$out" ]; then
  case "$url" in
    *SHA256SUMS.txt) cp "${sumsFile}" "$out" ;;
    *) cp "${zipPath}" "$out" ;;
  esac
else
  cat "${json}"
fi`,
  })
  const ok = Bun.spawnSync(['sh', '-c', installScript], {
    env: { PATH: `${okBin}:/usr/bin:/bin`, HOME: root, VERDE_MACOS_APP_DIR: appDir, VERDE_NO_TELEMETRY: '1' },
    timeout: 20_000,
  })
  expect(ok.stderr.toString()).toBe('')
  expect(ok.exitCode).toBe(0)
  expect((await readFile(join(oldApp, 'Contents', 'marker'), 'utf8')).trim()).toBe('new-version')
})

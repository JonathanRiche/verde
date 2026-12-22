//! Content for `/compare` (Verde next to other agent workspaces).
//!
//! One source feeds the HTML page (`routes/compare.tsx`), the raw markdown
//! mirror (`/compare.md`), and `/llms-full.txt`, so the claims cannot drift
//! between them.
//!
//! Every statement about another product must come from a fact checked
//! against that product's own repo, docs, or changelog on the date in
//! `COMPARE_LAST_CHECKED`. Unchecked cells say "Not checked"; do not fill
//! them from memory. Verde-side claims follow the README and desktop sources.
//!
//! Text fields are "rich" strings: `code` spans and [label](href) links only.

import { SITE_ORIGIN } from '../lib/seo'

export const COMPARE_LAST_CHECKED = 'December 22, 2026'
/** Verde release the Verde column and Verde-side text describe. */
export const COMPARE_VERDE_VERSION = 'v0.1.134'
export const COMPARE_ISSUES_URL = 'https://github.com/JonathanRiche/verde/issues/new'
export const COMPARE_TITLE = 'Verde compared with other agent workspaces'
export const COMPARE_DESCRIPTION =
  'An honest comparison of Verde with T3 Code, Conductor, Orca, Paseo, Paradev, Emdash, and herdr: app shell, telemetry, background agents, platforms, license, and the features Verde lacks.'

export const compareProducts = [
  'Verde',
  'T3 Code',
  'Conductor',
  'Orca',
  'Paseo',
  'Paradev',
  'Emdash',
  'herdr',
] as const

export interface CompareRow {
  label: string
  /** One cell per entry in `compareProducts`, in the same order. */
  cells: readonly string[]
}

const NC = 'Not checked'

export const compareRows: readonly CompareRow[] = [
  {
    label: 'App shell',
    cells: [
      'Native (Zig, own GPU UI)',
      'Electron',
      'Electron',
      'Electron',
      'Electron',
      'Electron',
      'Electron',
      'Native desktop app (Rust + GPUI); also a TUI',
    ],
  },
  {
    label: 'Telemetry by default',
    cells: [
      'None in the app; the install script counts installs (opt-out)',
      'On (opt-out)',
      'On (opt-out)',
      'On (opt-out)',
      'None',
      'On (opt-out)',
      'On (opt-out)',
      'Desktop app: on (opt-out). TUI: none found',
    ],
  },
  {
    label: 'Agents keep running after you quit',
    cells: [
      'Yes, by default',
      'Only when the server runs as a background service (`t3 up`)',
      'Local workspaces: no. Cloud workspaces: yes',
      'Yes (terminal sessions; not across a reboot)',
      'Only with "Keep daemon running after quit" enabled',
      'Yes (terminal sessions)',
      'Only with tmux sessions enabled',
      'Yes (terminal sessions; not across a reboot)',
    ],
  },
  {
    label: 'Desktop platforms',
    cells: [
      'Linux, macOS, Windows (x64)',
      'macOS, Windows, Linux',
      'macOS only (Windows/Linux waitlist)',
      'macOS, Windows, Linux',
      'macOS, Windows, Linux',
      'macOS, experimental Linux AppImage; no Windows',
      'macOS, Windows, Linux',
      'Linux, macOS, Windows',
    ],
  },
  {
    label: 'Web and phone',
    cells: [
      'Web client; iOS and Android in private beta',
      'Web, iOS, Android',
      'iOS app',
      'iOS, Android',
      'Web, iOS, Android',
      'iOS and Android on paid plans',
      NC,
      'iOS, Android',
    ],
  },
  {
    label: 'License and price',
    cells: [
      'MIT, free',
      'MIT, free',
      'Proprietary; cloud workspaces need a paid plan',
      'MIT, free',
      'Apache-2.0, free (hosted Hub has a paid Pro plan)',
      'MIT; free for 1 user, Pro $20/user/month billed monthly',
      'Apache-2.0, free',
      'Apache-2.0, free',
    ],
  },
  {
    label: 'Git worktree per task',
    cells: ['No', 'Yes', 'Yes', 'Yes', 'Yes', 'Yes', 'Yes', 'Yes'],
  },
  {
    label: 'Open PR, checks, and merge in the app',
    cells: ['Desktop app, GitHub only; merging only on the computer running Verde', 'Yes', 'Yes', 'Yes', 'Yes', 'Yes', 'Yes', NC],
  },
  {
    label: 'Issue intake (GitHub, Linear, …)',
    cells: ['GitHub Issues only (desktop app and web client)', 'Yes', 'Yes', 'Yes', 'GitHub issues; Linear through Paseo Hub', 'Yes (Linear on paid plans)', 'Yes', NC],
  },
  {
    label: 'Rewind a turn / checkpoints',
    cells: ['Claude chats on the desktop app only', 'Yes', 'Checkpoints show each turn’s changes; restoring not checked', 'Yes (chat view)', 'Yes', NC, NC, NC],
  },
]

/** Details behind the table cells: opt-out switches, renames, caveats. */
export const compareNotes: readonly string[] = [
  'Telemetry opt-outs. T3 Code sends usage events to its own service (Settings, `T3CODE_TELEMETRY_ENABLED=false`, or `DO_NOT_TRACK=1`). Conductor uses PostHog, with an in-app setting since v0.97.0. Orca uses PostHog (Settings, or `DO_NOT_TRACK=1`). Paradev uses PostHog and Sentry (Settings, or `DO_NOT_TRACK`). Emdash uses PostHog (`TELEMETRY_ENABLED=false`). The herdr desktop app sends a daily report (Settings, `HERDR_TELEMETRY=0`, or `DO_NOT_TRACK=1`); we found no telemetry code in the herdr TUI.',
  'The Verde app has no analytics or crash-reporting service. The `install.sh` script for Linux and macOS sends one anonymous message after a successful install or update: a random install ID, OS, architecture, version, and whether it was new. Set `VERDE_NO_TELEMETRY=1` or `DO_NOT_TRACK=1` to skip it; the [privacy page](https://verdeai.dev/privacy) has the details. The app writes a local `mcp-events.jsonl` log of MCP call outcomes on your machine and does not send it anywhere. It also looks up the latest Verde release on GitHub and each agent CLI’s public latest-version document; those are version checks, not usage reports. The agent CLIs you run keep their own telemetry settings.',
  'Conductor moved from Tauri to Electron in v0.95.0 (November 16, 2026). It is now part of Meta. Its announcement first said Conductor Cloud would shut down, then withdrew that and said development continues.',
  'T3 Code: when the desktop app runs the server itself, quitting the app stops it. T3 Connect is free for up to 3 host machines.',
  'Orca’s daemon keeps terminal sessions alive through quit, crash, and update, but not a reboot.',
  'Paseo’s regular desktop app is Electron. Its nightly builds include an experimental native client (GPUI) for Linux and macOS.',
  'Paradev was called Superset until October 26, 2026. It has been MIT-licensed since November 4, 2026 (Elastic License 2.0 before). Remote access, automations, Linear and Slack integration, cloud workspaces, and the phone apps need a paid plan.',
  'Emdash here means “Emdash Classic”, the open-source desktop app. It still gets fixes, but new development has moved to the cloud-first Emdash 2.0, which this page does not cover.',
  'herdr is a Rust terminal multiplexer (TUI); herdr-app is its native desktop app. The phone app works with the desktop app’s core, not with the TUI.',
  'Verde release builds are Linux x86_64, macOS, and Windows x64. Its iOS and Android apps are a private beta and are not in the app stores.',
]

export interface CompareItem {
  title: string
  body: string
}

/** The main differences, with the products that share them named. */
export const compareHighlights: readonly CompareItem[] = [
  {
    title: 'Native, not Electron.',
    body: 'Verde is a Zig app on its own GPU UI framework, Palette, and its browser pane uses the system webview instead of a bundled Chromium. T3 Code, Conductor, Orca, Paseo, Paradev, and Emdash are Electron apps. herdr’s desktop app is the other native one here (Rust + GPUI).',
  },
  {
    title: 'No telemetry in the app.',
    body: 'The Verde app has no analytics or crash reporting. The `install.sh` script sends one anonymous install count, which you can turn off. T3 Code, Conductor, Orca, Paradev, Emdash, and the herdr desktop app collect telemetry by default; each lets you turn it off. Paseo says it collects none either.',
  },
  {
    title: 'Agents keep running after you quit.',
    body: 'A headless session daemon owns every chat turn and terminal, so closing Verde does not stop your agents, and that is the default. Conductor’s local sessions end when the app closes, Paseo needs an opt-in setting, and T3 Code needs its server running as a background service. Orca, Paradev, and herdr also keep terminal sessions running after you quit; Emdash does with its tmux option.',
  },
]

export const verdeGaps: readonly CompareItem[] = [
  {
    title: 'No worktree per task.',
    body: 'Every other tool on this page can put each task in its own git worktree. Verde’s chats share the project’s checkout. Its Changes panel shows which chat changed which file, but it does not isolate them. You can run `git worktree add` yourself and import that folder as its own project; Verde will not create or clean it up for you.',
  },
  {
    title: 'Pull requests, checks, and merge work with GitHub only.',
    body: 'The desktop app commits a chat’s changes, pushes, opens the pull request, shows its checks, drafts failing check logs into the chat, and merges, all through the GitHub CLI (`gh`). Other Git hosts are not supported. Merging works only on the computer running Verde. The web client and phone apps can create a pull request but do not show checks or merge.',
  },
  {
    title: 'Issue intake is GitHub only.',
    body: 'You can start a chat from a GitHub issue in the desktop app and the web client. Verde does not read Linear or other trackers, and the phone apps cannot pick an issue yet.',
  },
  {
    title: 'Rewind works for Claude chats only.',
    body: 'In the desktop app you can rewind a Claude chat to one of your earlier messages. That restores the conversation and the files the chat changed, except files edited since by you or another chat. Undo lasts until your next message. Chats with other providers cannot be rewound yet, and the web and phone clients cannot rewind.',
  },
  {
    title: 'No plugins.',
    body: 'Verde has no plugin system. You can script the running app from your shell with `verde live`, give agents control over MCP, and add your own ACP agents in settings.',
  },
  {
    title: 'No phone apps in the stores yet.',
    body: 'The iOS and Android apps are a private beta. The web client works today.',
  },
  {
    title: 'A reboot still interrupts running work.',
    body: 'The daemon survives closing the app, not a reboot of the machine. When Verde next starts it continues interrupted chat turns, up to two tries each, unless you turn that off. Programs in terminal panes are gone.',
  },
]

export const pickSomethingElse: readonly CompareItem[] = [
  {
    title: 'You want every task isolated in its own worktree automatically.',
    body: 'Any of the other seven tools does this.',
  },
  {
    title: 'Your pull requests are not on GitHub.',
    body: 'Verde’s pull request, checks, and merge flow works with GitHub only. T3 Code, Conductor, Orca, Paseo, Paradev, and Emdash cover checks and merge inside the app. T3 Code, Orca, and Paseo also handle GitLab, and T3 Code supports Bitbucket and Azure DevOps; we did not check the others.',
  },
  {
    title: 'Your work starts from a tracker other than GitHub Issues.',
    body: 'Verde reads GitHub issues only. T3 Code, Conductor, Orca, and Emdash take Linear issues; Paradev does on its paid plans, and Paseo through Paseo Hub.',
  },
  {
    title: 'You rely on rewinding agents other than Claude to an earlier turn.',
    body: 'Verde rewinds Claude chats only. T3 Code, Orca, and Paseo can rewind other agents too; support varies by agent.',
  },
  {
    title: 'You need a phone app from the app stores today.',
    body: 'T3 Code, Orca, Paseo, and herdr have one; Conductor on iOS; Paradev on its paid plans.',
  },
  {
    title: 'You want agents running on hosted machines while your laptop is off.',
    body: 'Conductor’s cloud workspaces keep going after you close the app, and Paradev has cloud workspaces too; both need a paid plan. Verde only connects to machines you run yourself.',
  },
  {
    title: 'You want a terminal multiplexer, not a GUI.',
    body: 'herdr’s TUI is a Rust terminal multiplexer, Apache-2.0, and we found no telemetry code in it.',
  },
]

/** Markdown version of the page, for `/compare.md` and `/llms-full.txt`. */
export function renderCompareMarkdown(): string {
  const lines: string[] = [
    `# ${COMPARE_TITLE}`,
    '',
    `Source: ${SITE_ORIGIN}/compare`,
    `Last checked: ${COMPARE_LAST_CHECKED}. Competitor facts come from each tool's own repo, docs, or changelog on that date. Verde's own column describes Verde ${COMPARE_VERDE_VERSION}. These products change fast; report a mistake at ${COMPARE_ISSUES_URL}.`,
    '',
    '## Where Verde is different',
    '',
  ]
  for (const item of compareHighlights) lines.push(`- **${item.title}** ${item.body}`)
  lines.push('', '## At a glance', '')
  lines.push(`| | ${compareProducts.join(' | ')} |`)
  lines.push(`| --- | ${compareProducts.map(() => '---').join(' | ')} |`)
  for (const row of compareRows) lines.push(`| ${row.label} | ${row.cells.join(' | ')} |`)
  lines.push('', '### Notes', '')
  for (const note of compareNotes) lines.push(`- ${note}`)
  lines.push('', '## Where Verde is behind', '')
  for (const item of verdeGaps) lines.push(`- **${item.title}** ${item.body}`)
  lines.push('', '## When to pick something else', '')
  for (const item of pickSomethingElse) lines.push(`- **${item.title}** ${item.body}`)
  lines.push(
    '',
    `Moving from Conductor? See [Coming from Conductor](${SITE_ORIGIN}/docs/coming-from-conductor).`,
    '',
  )
  return lines.join('\n')
}

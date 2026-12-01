import { expect, test } from 'bun:test'

import {
  MAX_SNIPPET_BYTES, MAX_SNIPPET_LINES, capSnippet, changeBlocks, commentTargetThreadId, formatDraft, lineSummary, mentionPath,
  selectionComment, snippetCounts,
} from './diff_comment.ts'
import { foldPatchLines, parsePatchLines } from './diff_lines.ts'

// The first four tests mirror the Zig tests in diff_comment.zig (desktop
// packages/desktop/src/state/diff_comment.zig, shared with mobile as
// packages/client_core/src/shared/diff_comment.zig) one for one, with the same
// expected strings, so the two formatters cannot drift. Change both together.

const utf8Length = (text) => new TextEncoder().encode(text).length

test('diff comment whole-file draft keeps the transcript format and appends', () => {
  const summary = lineSummary('@@ -10,2 +12,7 @@ fn a\n x\n@@ -40 +40 @@\n-y\n+z\n')
  expect(summary).toBe('lines 12-18, 40')
  expect(formatDraft('', { path: 'src/a.zig', additions: 3, deletions: 1, line_summary: summary }))
    .toBe('About your edit to @src/a.zig (+3/-1, lines 12-18, 40): ')
  expect(formatDraft('Earlier note', { path: 'b.zig', additions: 0, deletions: 0 }))
    .toBe('Earlier note\nAbout your edit to @b.zig (+0/-0): ')
  expect(lineSummary('no hunks here')).toBeNull()
  expect(lineSummary('@@ -1 +1 @@\n@@ -2 +2 @@\n@@ -3 +3 @@\n@@ -4 +4 @@\n@@ -5 +5 @@\n@@ -6 +6 @@\n')).toBe('lines 1, 2, 3, 4, +2 more')
})

test('diff comment picked lines name the range and quote the lines', () => {
  const snippet = ' keep\n-old value\n+new value\n+more\n'
  const counts = snippetCounts(snippet)
  expect(counts.additions).toBe(2)
  expect(counts.deletions).toBe(1)
  expect(formatDraft('Look at these.\n', {
    path: 'src/a.zig', additions: counts.additions, deletions: counts.deletions,
    lines: { side: 'new', first: 12, last: 14 }, snippet,
  })).toBe('Look at these.\nAbout your edit to @src/a.zig (+2/-1, lines 12-14):\n```diff\n keep\n-old value\n+new value\n+more\n```\n')
  // Deletion-only picks cite the old side; one line reads "line N".
  expect(formatDraft('', { path: 'a', additions: 0, deletions: 1, lines: { side: 'old', first: 7, last: 7 }, snippet: '-gone' }))
    .toBe('About your edit to @a (+0/-1, old line 7):\n```diff\n-gone\n```\n')
  // Context-only picks carry no counts; a fence in the code lengthens ours.
  expect(formatDraft('', { path: 'a.md', additions: 0, deletions: 0, lines: { side: 'new', first: 1, last: 2 }, snippet: ' ```zig\r\n ```\r\n' }))
    .toBe('About your edit to @a.md (lines 1-2):\n````diff\n ```zig\n ```\n````\n')
})

test('diff comment caps quoted lines and bytes', () => {
  let snippet = ''
  for (let index = 0; index < MAX_SNIPPET_LINES + 5; index += 1) snippet += `+line ${index}\n`
  const kept = capSnippet(snippet)
  expect(kept.omitted).toBe(5)
  expect(kept.text.endsWith('+line 39')).toBe(true)
  const draft = formatDraft('', { path: 'a', additions: 45, deletions: 0, lines: { side: 'new', first: 1, last: 45 }, snippet })
  expect(draft.endsWith('+line 39\n```\n(… 5 more lines not shown)\n')).toBe(true)

  // Byte cap: whole lines only, and one huge line is cut on a UTF-8 boundary.
  const wide = `+${'é'.repeat(2500)}\n+short\n`
  const wide_kept = capSnippet(wide)
  expect(wide_kept.omitted).toBe(1)
  expect(utf8Length(wide_kept.text)).toBeLessThanOrEqual(MAX_SNIPPET_BYTES)
  expect(wide_kept.text.includes('�')).toBe(false)
  const two = `+${'a'.repeat(3000)}\n+${'b'.repeat(3000)}\n`
  const two_kept = capSnippet(two)
  expect(two_kept.omitted).toBe(1)
  expect(utf8Length(two_kept.text)).toBe(3001)
})

test('diff comment mention paths are project-relative when inside the project', () => {
  expect(mentionPath('/w/proj/src/a.zig', '/w/proj')).toBe('src/a.zig')
  expect(mentionPath('/w/proj/src/a.zig', '/w/proj/')).toBe('src/a.zig')
  expect(mentionPath('/w/project2/a.zig', '/w/proj')).toBe('/w/project2/a.zig')
  expect(mentionPath('/elsewhere/a.zig', '/w/proj')).toBe('/elsewhere/a.zig')
  expect(mentionPath('rel/a.zig', '/w/proj')).toBe('rel/a.zig')
  expect(mentionPath('/w/proj', '/w/proj')).toBe('/w/proj')
})

// ---- Web-only glue (not in the Zig file) ------------------------------------

// Mirrors workspace_changes_controller.zig "comments go to the filtered chat,
// else a single confident owner".
test('comments go to the filtered chat, else a single confident owner', () => {
  const mine = { owners: [{ local_thread_id: 't-a', unclear: false }] }
  const unassigned = { owners: [] }
  const shared = { owners: [{ local_thread_id: 't-a', unclear: false }, { local_thread_id: 't-b', unclear: false }] }
  expect(commentTargetThreadId('all', mine)).toBe('t-a')
  expect(commentTargetThreadId('all', unassigned)).toBeNull()
  expect(commentTargetThreadId('all', shared)).toBeNull()
  expect(commentTargetThreadId('all', null)).toBeNull()
  expect(commentTargetThreadId('t-b', shared)).toBe('t-b')
  expect(commentTargetThreadId('unassigned', unassigned)).toBeNull()
  expect(commentTargetThreadId('all', { owners: [{ local_thread_id: 't-a', unclear: true }] })).toBeNull()
})

const PATCH = [
  'diff --git a/src/a.zig b/src/a.zig',
  '@@ -10,4 +12,5 @@',
  ' keep',
  '-old value',
  '+new value',
  '+more',
  ' tail',
  '@@ -40,1 +43,1 @@',
  '-x',
  '+y',
].join('\n')

test('a line selection quotes the highlighted lines with the desktop range', () => {
  const lines = parsePatchLines(PATCH)
  // New lines 12-14: context + both additions; the deletion has no new number.
  const picked = selectionComment(lines, { side: 'new', start: 12, end: 14 })
  expect(picked).toEqual({ lines: { side: 'new', first: 12, last: 14 }, snippet: ' keep\n+new value\n+more\n' })
  const counts = snippetCounts(picked.snippet)
  expect(formatDraft('', { path: 'src/a.zig', ...counts, lines: picked.lines, snippet: picked.snippet }))
    .toBe('About your edit to @src/a.zig (+2/-0, lines 12-14):\n```diff\n keep\n+new value\n+more\n```\n')
  // A deletion-only pick cites the old side.
  expect(selectionComment(lines, { side: 'old', start: 11, end: 11 })).toEqual({ lines: { side: 'old', first: 11, last: 11 }, snippet: '-old value\n' })
  // Nothing on that side in range.
  expect(selectionComment(lines, { side: 'new', start: 100, end: 120 })).toBeNull()
})

test('change blocks sit under their fold row and skip context-only runs', () => {
  const patch = ['@@ -1,12 +1,12 @@', ' a', '-b', '+B', ' c', ' d', ' e', ' f', ' g', ' h', ' i', ' j', ' k', '+l', '@@ -30,3 +30,3 @@', ' x', ' y', ' z'].join('\n')
  const items = foldPatchLines(parsePatchLines(patch))
  const blocks = changeBlocks(items)
  expect(blocks.length).toBe(2)
  // The first run has no fold above it: the top of the diff anchors it.
  expect(blocks[0].anchor).toBeNull()
  expect(blocks[0].lines.map((line) => line.text)).toEqual(['a', 'b', 'B', 'c', 'd', 'e'])
  expect(blocks[1].anchor).not.toBeNull()
  expect(blocks[1].lines.map((line) => line.text)).toEqual(['i', 'j', 'k', 'l'])
  // The trailing context-only hunk (after a fold) yields no block.
  expect(changeBlocks(foldPatchLines(parsePatchLines('@@ -1,2 +1,2 @@\n a\n b')))).toEqual([])
})

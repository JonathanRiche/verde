import { expect, test } from 'bun:test'
import { JSDOM } from 'jsdom'
import { applyHighlights, textRanges } from './dom_highlight'

function fixture(html) {
  const { window } = new JSDOM(`<main><div data-transcript-item="r:one">${html}</div></main>`)
  return { row: window.document.querySelector('[data-transcript-item]'), host: window.document.querySelector('main'), window }
}

test('finds a literal across code token spans and restores the original text nodes', () => {
  const { row, host } = fixture('<pre><span class="tok-1">alpha</span><span class="tok-2">::</span><span>beta alpha::beta</span></pre>')
  const original = row.innerHTML
  const textNode = row.querySelector('span').firstChild
  const { current, passive } = textRanges(row, { query: 'alpha::beta', caseSensitive: true }, 0)
  expect(current.toString()).toBe('alpha::beta')
  expect(passive.map(range => range.toString())).toEqual(['alpha::beta'])
  const paint = applyHighlights(host, passive, current)
  expect(row.querySelectorAll('mark.chat-find-current')).toHaveLength(3)
  expect(row.querySelector('span').firstChild).toBe(textNode)
  expect(row.textContent).toBe('alpha::beta alpha::beta')
  paint.clear()
  expect(row.innerHTML).toBe(original)
  expect(row.querySelector('span').firstChild).toBe(textNode)
})

test('fallback handles markup-looking queries as text and keeps concurrent text updates', () => {
  const { row, host } = fixture('<p>&lt;img src=x onerror=alert(1)&gt;</p>')
  const node = row.querySelector('p').firstChild
  const { passive } = textRanges(row, { query: '<img src=x onerror=alert(1)>', caseSensitive: true })
  const paint = applyHighlights(host, passive)
  expect(row.querySelector('img')).toBeNull()
  expect(row.querySelector('mark').textContent).toBe('<img src=x onerror=alert(1)>')
  node.data = 'new live text'
  paint.clear()
  expect(row.querySelector('p').firstChild).toBe(node)
  expect(row.textContent).toBe('new live text')
})

test('fallback does not restore stale text when a live text node is cleared to empty', async () => {
  const { row, host } = fixture('<p>token</p>')
  const node = row.querySelector('p').firstChild
  const { passive } = textRanges(row, { query: 'token', caseSensitive: true })
  const paint = applyHighlights(host, passive)
  node.data = ''
  await Promise.resolve()
  paint.clear()
  expect(row.querySelector('p').firstChild).toBe(node)
  expect(row.textContent).toBe('')
})

test('caps painted hits, reserves an active hit beyond the cap, and skips hidden text and control labels', () => {
  const { row } = fixture('<button>x</button><span hidden>x</span><p>' + 'x '.repeat(100) + '</p>')
  const { current, passive, count } = textRanges(row, { query: 'x', caseSensitive: true }, 88)
  expect(count).toBe(100)
  expect(passive).toHaveLength(63)
  expect(current.startOffset).toBe(176)
  expect(current.toString()).toBe('x')
})

test('CSS highlight layers leave the transcript DOM unchanged and clean up independently', () => {
  const { row, host, window } = fixture('token token')
  window.CSS = { highlights: new Map() }
  window.Highlight = class extends Set {}
  const { passive, current } = textRanges(row, { query: 'token', caseSensitive: true }, 0)
  const otherHost = window.document.createElement('main')
  const first = applyHighlights(host, passive, current)
  const second = applyHighlights(otherHost, passive)
  expect(row.innerHTML).toBe('token token')
  expect(window.CSS.highlights.get('chat-find-active').size).toBe(1)
  first.clear()
  expect(window.CSS.highlights.has('chat-find-active')).toBeFalse()
  expect(window.CSS.highlights.has('chat-find')).toBeTrue()
  second.clear()
  expect(window.CSS.highlights.size).toBe(0)
})

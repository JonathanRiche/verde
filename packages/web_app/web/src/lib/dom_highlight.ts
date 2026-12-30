import { MAX_RENDERED_HITS, occurrences, type SearchOptions } from './chat_find'

const OMIT = 'button:not([data-find-text]), input, textarea, select, svg, script, style, [hidden], [aria-hidden="true"], [data-find-ignore]'
const BLOCK = 'article, blockquote, div, h1, h2, h3, h4, h5, h6, li, p, pre, td, th, tr, section'
interface Segment { node: Text; start: number; end: number }

/** Collect ranges from the rendered text, including adjacent syntax token spans. */
export function textRanges(row: HTMLElement, options: Pick<SearchOptions, 'query' | 'caseSensitive'>, active = -1) {
  const walker = row.ownerDocument.createTreeWalker(row, 4 /* SHOW_TEXT */)
  let text = ''
  const segments: Segment[] = []
  let previousBlock: Element | null = null
  let previousNode: Text | undefined
  for (let next = walker.nextNode(); next; next = walker.nextNode()) {
    const node = next as Text
    const parent = node.parentElement
    if (!node.length || !parent) continue
    if (parent.closest(OMIT) || parent.closest('[data-transcript-item]') !== row) {
      if (text && previousNode) text += '\n'
      previousNode = undefined
      continue
    }
    const block = parent.closest(BLOCK)
    // Do not join visible text across a block or an explicit Markdown break.
    if (text && (block !== previousBlock || previousNode?.nextSibling?.nodeName === 'BR')) text += '\n'
    const start = text.length
    text += node.data
    segments.push({ node, start, end: text.length })
    previousBlock = block
    previousNode = node
  }

  const passive: Range[] = []
  let current: Range | undefined
  let segment = 0
  let count = 0
  for (const offset of occurrences(text, options)) {
    const index = count++
    if (index >= MAX_RENDERED_HITS - Number(active >= MAX_RENDERED_HITS) && index !== active) continue
    while (segments[segment]!.end <= offset) segment++
    const first = segments[segment]!
    const end = offset + options.query.length
    let last = first
    while (last.end < end) last = segments[++segment]!
    const range = row.ownerDocument.createRange()
    range.setStart(first.node, offset - first.start)
    range.setEnd(last.node, end - last.start)
    if (index === active) current = range
    else passive.push(range)
  }
  return { passive, current, count }
}

interface DecoratedSpan { from: number; to: number; active: boolean }

function markRanges(host: HTMLElement, passive: Range[], active?: Range) {
  const spans = new Map<Text, DecoratedSpan[]>()
  const add = (range: Range, current: boolean) => {
    const addNode = (node: Text) => {
      if (node.parentElement?.closest(OMIT)) return
      const from = node === range.startContainer ? range.startOffset : 0
      const to = node === range.endContainer ? range.endOffset : node.length
      if (from === to) return
      const nodeSpans = spans.get(node) ?? []
      nodeSpans.push({ from, to, active: current })
      spans.set(node, nodeSpans)
    }
    if (range.startContainer === range.endContainer) {
      addNode(range.startContainer as Text)
      return
    }
    const walker = host.ownerDocument.createTreeWalker(range.commonAncestorContainer, 4)
    walker.currentNode = range.startContainer
    addNode(walker.currentNode as Text)
    while (walker.currentNode !== range.endContainer && walker.nextNode()) addNode(walker.currentNode as Text)
  }
  for (const range of passive) add(range, false)
  if (active) add(active, true)
  const restore: Array<() => void> = []
  let activeMark: HTMLElement | undefined
  const mutated = new WeakSet<Text>()
  let mutationObserver: MutationObserver | undefined
  const tracked = new Set<Text>()
  for (const [node, highlights] of spans) {
    const doc = node.ownerDocument
    const original = node.data
    const fragment = doc.createDocumentFragment()
    let offset = 0
    for (const span of highlights.sort((a, b) => a.from - b.from)) {
      if (offset < span.from) fragment.append(doc.createTextNode(original.slice(offset, span.from)))
      const mark = doc.createElement('mark')
      mark.className = span.active ? 'chat-find-hit chat-find-current' : 'chat-find-hit'
      mark.textContent = original.slice(span.from, span.to)
      fragment.append(mark)
      if (span.active && !activeMark) activeMark = mark
      offset = span.to
    }
    if (offset < original.length) fragment.append(doc.createTextNode(original.slice(offset)))
    const added = [...fragment.childNodes]
    // Keep Solid's original node in place so its next reactive text update
    // still reaches the transcript. Track external characterData mutations so
    // cleanup never resurrects stale text even if Solid sets `node.data = ''`.
    node.data = ''
    tracked.add(node)
    node.after(fragment)
    restore.push(() => {
      if (node.parentNode && !mutated.has(node) && node.data === '') node.data = original
      for (const decoration of added) decoration.parentNode?.removeChild(decoration)
    })
  }
  const Observer = host.ownerDocument.defaultView?.MutationObserver ?? globalThis.MutationObserver
  const recordMutations = (records: MutationRecord[]) => {
    for (const record of records) {
      if (record.type === 'characterData' && tracked.has(record.target as Text)) {
        mutated.add(record.target as Text)
      }
    }
  }
  if (tracked.size > 0 && typeof Observer === 'function') {
    mutationObserver = new Observer(recordMutations)
    mutationObserver.observe(host, { characterData: true, subtree: true })
  }
  return {
    rect: () => activeMark?.getBoundingClientRect(),
    clear: () => {
      if (mutationObserver) {
        recordMutations(mutationObserver.takeRecords())
        mutationObserver.disconnect()
      }
      restore.forEach(restoreNode => restoreNode())
    },
  }
}

const layers = new Map<HTMLElement, { passive: Range[]; active?: Range }>()
type HighlightLayer = Set<Range> & { priority: number }
type HighlightWindow = Window & {
  CSS?: { highlights?: Map<string, HighlightLayer> }
  Highlight?: new (...ranges: Range[]) => HighlightLayer
}

export function applyHighlights(host: HTMLElement, passive: Range[], active?: Range) {
  const view = host.ownerDocument.defaultView as HighlightWindow | null
  const registry = view?.CSS?.highlights
  const Highlight = view?.Highlight
  if (!registry || !Highlight) return markRanges(host, passive, active)
  const repaint = () => {
    const hits = new Highlight()
    const current = new Highlight()
    current.priority = 1
    for (const layer of layers.values()) {
      for (const hit of layer.passive) hits.add(hit)
      if (layer.active) current.add(layer.active)
    }
    if (hits.size) registry.set('chat-find', hits)
    else registry.delete('chat-find')
    if (current.size) registry.set('chat-find-active', current)
    else registry.delete('chat-find-active')
  }
  layers.set(host, { passive, active })
  repaint()
  return { rect: () => active?.getBoundingClientRect(), clear: () => { layers.delete(host); repaint() } }
}

//! First-prompt chat title fallback shared by the web send path and tests.

function isMarkdownWordChar(ch: string): boolean {
  return /^[A-Za-z0-9]$/.test(ch)
}

function findMarkdownLink(text: string, openBracket: number): { labelEnd: number; closeParen: number } | null {
  let i = openBracket + 1
  let depth = 1
  while (i < text.length) {
    const ch = text[i]
    if (ch === '\n' || ch === '\r') return null
    if (ch === '[') depth += 1
    else if (ch === ']') {
      depth -= 1
      if (depth === 0) break
    }
    i += 1
  }
  if (i >= text.length || text[i] !== ']') return null
  const labelEnd = i
  if (labelEnd + 1 >= text.length || text[labelEnd + 1] !== '(') return null
  let j = labelEnd + 2
  let parenDepth = 1
  while (j < text.length) {
    const ch = text[j]
    if (ch === '\n' || ch === '\r') return null
    if (ch === '(') parenDepth += 1
    else if (ch === ')') {
      parenDepth -= 1
      if (parenDepth === 0) return { labelEnd, closeParen: j }
    }
    j += 1
  }
  return null
}

/// Mirror desktop chat_threads.makeThreadTitle for the first accepted prompt.
/// This durable fallback remains when automatic titles are disabled or the
/// configured title provider fails.
export function makeThreadTitle(prompt: string): string {
  const trimmed = prompt.replace(/^[\t\n\v\f\r ]+|[\t\n\v\f\r ]+$/g, '')
  if (!trimmed) return 'New chat'
  const encoder = new TextEncoder()
  const isWs = (ch: string) => /^[\t\n\v\f\r ]$/.test(ch)
  let title = ''
  let bytes = 0
  let sawSpace = false
  let truncatedMidWord = false
  let atLineStart = true
  let linkLabelEnd: number | null = null
  let linkCloseParen = 0
  let i = 0

  while (i < trimmed.length) {
    if (atLineStart) {
      while (i < trimmed.length && (trimmed[i] === ' ' || trimmed[i] === '\t')) i += 1
      if (i >= trimmed.length) break
      if (trimmed[i] === '\n' || trimmed[i] === '\r') {
        i += 1
        continue
      }
      if (trimmed[i] === '>') {
        i += 1
        if (i < trimmed.length && trimmed[i] === ' ') i += 1
        continue
      }
      if (trimmed[i] === '#') {
        let hashes = i
        while (hashes < trimmed.length && trimmed[hashes] === '#') hashes += 1
        if (hashes < trimmed.length && (trimmed[hashes] === ' ' || trimmed[hashes] === '\t')) {
          i = hashes + 1
          while (i < trimmed.length && (trimmed[i] === ' ' || trimmed[i] === '\t')) i += 1
          atLineStart = false
          continue
        }
      }
      if (
        (trimmed[i] === '-' || trimmed[i] === '*' || trimmed[i] === '+') &&
        i + 1 < trimmed.length &&
        (trimmed[i + 1] === ' ' || trimmed[i + 1] === '\t')
      ) {
        i += 2
        while (i < trimmed.length && (trimmed[i] === ' ' || trimmed[i] === '\t')) i += 1
        atLineStart = false
        continue
      }
      atLineStart = false
    }

    if (linkLabelEnd !== null && i === linkLabelEnd) {
      i = linkCloseParen + 1
      linkLabelEnd = null
      continue
    }

    const ch = trimmed[i]
    if (ch === '\n' || ch === '\r') {
      if (bytes > 0 && !sawSpace) {
        if (bytes < 96) {
          title += ' '
          bytes += 1
        }
        sawSpace = true
      }
      atLineStart = true
      linkLabelEnd = null
      i += 1
      continue
    }

    if (linkLabelEnd === null) {
      if (ch === '!' && i + 1 < trimmed.length && trimmed[i + 1] === '[') {
        const link = findMarkdownLink(trimmed, i + 1)
        if (link) {
          linkLabelEnd = link.labelEnd
          linkCloseParen = link.closeParen
          i += 2
          continue
        }
      } else if (ch === '[') {
        const link = findMarkdownLink(trimmed, i)
        if (link) {
          linkLabelEnd = link.labelEnd
          linkCloseParen = link.closeParen
          i += 1
          continue
        }
      }
    }

    if (ch === '`') {
      i += 1
      continue
    }
    if ((ch === '*' || ch === '~') && i + 1 < trimmed.length && trimmed[i + 1] === ch) {
      i += 2
      continue
    }
    if (ch === '*') {
      const prevWs = i === 0 || isWs(trimmed[i - 1])
      const nextWs = i + 1 >= trimmed.length || isWs(trimmed[i + 1])
      if (!(prevWs && nextWs)) {
        i += 1
        continue
      }
    }
    if (ch === '_') {
      let runEnd = i + 1
      while (runEnd < trimmed.length && trimmed[runEnd] === '_') runEnd += 1
      const prevWord = i > 0 && isMarkdownWordChar(trimmed[i - 1])
      const nextWord = runEnd < trimmed.length && isMarkdownWordChar(trimmed[runEnd])
      if (runEnd - i <= 2 && !(prevWord && nextWord)) {
        i = runEnd
        continue
      }
    }

    if (isWs(ch)) {
      if (bytes === 0 || sawSpace) {
        i += 1
        continue
      }
      sawSpace = true
      if (bytes < 96) {
        title += ' '
        bytes += 1
      }
      i += 1
      continue
    }

    const cp = trimmed.codePointAt(i)!
    const glyph = String.fromCodePoint(cp)
    const glyphBytes = encoder.encode(glyph).length
    if (bytes + glyphBytes > 96) {
      if (!sawSpace) truncatedMidWord = true
      break
    }
    sawSpace = false
    title += glyph
    bytes += glyphBytes
    i += glyph.length
  }

  if (truncatedMidWord) {
    const lastSpace = title.lastIndexOf(' ')
    if (lastSpace > 0) title = title.slice(0, lastSpace)
  }
  return title.trimEnd() || 'New chat'
}

/// Empty-thread labels emitted by the daemon, native desktop, and web app.
export function isPlaceholderThreadTitle(title: string): boolean {
  return title === 'New Chat' || title === 'New chat' || title === 'New thread'
}

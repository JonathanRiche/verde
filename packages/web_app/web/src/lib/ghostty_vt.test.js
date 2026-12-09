import { describe, expect, test } from 'bun:test'
import { readFileSync } from 'node:fs'
import { instantiateGhostty, simdSupported } from './ghostty_vt'

const WASM_PATH = new URL('../assets/ghostty-vt.wasm', import.meta.url)

describe('ghostty_vt (libghostty-vt vt-1.0.2 WASM)', () => {
  test('instantiates the vendored WASM, renders styled cells, caches clean snapshots, scrolls, and resizes', async () => {
    expect(simdSupported()).toBe(true)

    const runtime = await instantiateGhostty(readFileSync(WASM_PATH))
    const term = runtime.createTerminal({ cols: 40, rows: 4, maxScrollback: 50 })

    try {
      // Write styled text: bold + palette fg 196 + truecolor bg (10,20,30), dim, inverse, hidden.
      term.write('\x1b[1;38;5;196;48;2;10;20;30mHi\x1b[0m \x1b[2mD\x1b[0m\x1b[7mI\x1b[0m\x1b[8mX\x1b[0m')

      const snap1 = term.snapshot()
      expect(snap1.cols).toBe(40)
      expect(snap1.rows.length).toBe(4)
      expect(snap1.palette.length).toBe(256)
      expect(snap1.defaultBackground?.kind).toBe('rgb')
      expect(snap1.defaultForeground?.kind).toBe('rgb')
      expect(snap1.cursor?.visible).toBe(true)
      expect(snap1.cursor?.y).toBe(0)
      expect(snap1.cursor?.x).toBe(6)

      const row0 = new Map(snap1.rows[0].cells.map((cell) => [cell.x, cell]))
      expect(row0.get(0)?.text).toBe('H')
      expect(row0.get(0)?.style?.bold).toBe(true)
      expect(row0.get(0)?.style?.foreground).toEqual({ kind: 'palette', index: 196 })
      expect(row0.get(0)?.style?.background).toEqual({ kind: 'rgb', red: 10, green: 20, blue: 30 })

      expect(row0.get(3)?.text).toBe('D')
      expect(row0.get(3)?.style?.dim).toBe(true)
      expect(row0.get(4)?.text).toBe('I')
      expect(row0.get(4)?.style?.inverse).toBe(true)
      expect(row0.get(5)?.text).toBe('X')
      expect(row0.get(5)?.style?.invisible).toBe(true)

      // Dirty flag was cleared by RS_OPTION_DIRTY=1, so a second snapshot reuses cache.
      const snap2 = term.snapshot()
      expect(snap2).toBe(snap1)

      // Push enough lines to populate scrollback and verify viewport scrolling.
      for (let i = 1; i <= 12; i += 1) {
        term.write(`\r\nline-${i}`)
      }
      const atBottom = term.snapshot()
      expect(atBottom.totalRows).toBeGreaterThan(atBottom.visibleRows)
      expect(atBottom.startRow + atBottom.visibleRows).toBe(atBottom.totalRows)

      term.scrollBy(-4)
      const scrolled = term.snapshot()
      expect(scrolled.startRow).toBeLessThan(atBottom.startRow)

      term.scrollToBottom()
      const backAtBottom = term.snapshot()
      expect(backAtBottom.startRow + backAtBottom.visibleRows).toBe(backAtBottom.totalRows)

      // Resize and confirm snapshot reflects the updated geometry.
      term.resize(60, 6)
      const resized = term.snapshot()
      expect(resized.cols).toBe(60)
      expect(resized.rows.length).toBe(6)
    } finally {
      term.dispose()
    }
  })
})

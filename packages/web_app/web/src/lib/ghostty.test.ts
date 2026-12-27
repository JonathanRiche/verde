import { describe, expect, test } from 'bun:test'

import { paintGhostty, type GhosttySnapshot } from './ghostty.ts'

describe('paintGhostty', () => {
  test('renders bold font for bold WASM snapshot cells without live desktop cells', () => {
    const prevWindow = (globalThis as { window?: unknown }).window
    const prevDocument = (globalThis as { document?: unknown }).document
    const prevGetComputedStyle = (globalThis as { getComputedStyle?: unknown }).getComputedStyle
    ;(globalThis as { window?: unknown }).window = {
      innerWidth: 1280,
      devicePixelRatio: 1,
      matchMedia: () => ({ matches: false }),
    }
    ;(globalThis as { document?: unknown }).document = {
      documentElement: {},
    }
    ;(globalThis as { getComputedStyle?: unknown }).getComputedStyle = () => ({
      getPropertyValue: () => '',
    })

    try {
      const drawn: Array<{ text: string; font: string }> = []
      const ctx = {
        font: '',
        fillStyle: '',
        imageSmoothingEnabled: true,
        textBaseline: '',
        textAlign: '',
        measureText: () => ({ width: 8 }),
        setTransform: () => {},
        fillRect: () => {},
        fillText(text: string) {
          drawn.push({ text, font: this.font })
        },
      }
      const canvas = {
        clientWidth: 800,
        clientHeight: 400,
        width: 0,
        height: 0,
        style: { width: '', height: '' },
        parentElement: { clientWidth: 800, clientHeight: 400 },
        getContext: () => ctx,
      } as unknown as HTMLCanvasElement

      const snap: GhosttySnapshot = {
        cols: 4,
        visibleRows: 1,
        totalRows: 1,
        startRow: 0,
        palette: [],
        defaultForeground: null,
        defaultBackground: null,
        cursorColor: null,
        cursor: null,
        rows: [
          {
            y: 0,
            cells: [
              {
                x: 0,
                text: 'B',
                width: 1,
                style: {
                  foreground: null,
                  background: null,
                  bold: true,
                  dim: false,
                  inverse: false,
                  invisible: false,
                },
              },
              {
                x: 1,
                text: 'N',
                width: 1,
                style: {
                  foreground: null,
                  background: null,
                  bold: false,
                  dim: false,
                  inverse: false,
                  invisible: false,
                },
              },
            ],
          },
        ],
      }

      const metrics = paintGhostty(canvas, { snap, cols: 4, rows: 1 })
      expect(metrics).not.toBeNull()
      expect(drawn).toHaveLength(2)
      expect(drawn[0]?.text).toBe('B')
      expect(drawn[0]?.font.startsWith('bold ')).toBe(true)
      expect(drawn[1]?.text).toBe('N')
      expect(drawn[1]?.font.startsWith('bold ')).toBe(false)
    } finally {
      ;(globalThis as { window?: unknown }).window = prevWindow
      ;(globalThis as { document?: unknown }).document = prevDocument
      ;(globalThis as { getComputedStyle?: unknown }).getComputedStyle = prevGetComputedStyle
    }
  })
})

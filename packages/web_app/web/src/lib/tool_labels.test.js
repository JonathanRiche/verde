import { describe, expect, test } from 'bun:test'
import { toolDenied, toolLabel, TOOL_DENIED_TEXT } from './tool_labels'

describe('live tool labels', () => {
  test('a command says Ran only once it ran', () => {
    const label = (status) => toolLabel('execute', status, null, null)
    expect(['pending', 'in_progress', 'completed', 'failed', 'cancelled'].map(label))
      .toEqual(['Command', 'Command', 'Ran command', 'Command failed', 'Command stopped'])
  })
  test('a refused call says denied, whatever its provider named it', () => {
    expect(toolLabel('execute', 'cancelled', 'bash', TOOL_DENIED_TEXT)).toBe('Command denied')
    expect(toolLabel('edit', 'cancelled', null, TOOL_DENIED_TEXT)).toBe('Edit denied')
    expect(toolLabel('read', 'completed', 'Read a', null)).toBe('Read a')
    expect(toolDenied('cancelled', 'MCP tool', `Input:\nx\n\nError:\n${TOOL_DENIED_TEXT}`)).toBe(true)
    expect(toolDenied('cancelled', 'Command stopped', 'Input:\nx')).toBe(false)
  })
})

import { expect, test } from 'bun:test'
import { orchestratingKey, orchestratingLabel, workingChildrenByChat } from './orchestrating.ts'

const row = (workspace_id, local_thread_id, working_children) => ({ workspace_id, local_thread_id, working_children })

test('a snapshot marks exactly the chats whose children are working', () => {
  const map = workingChildrenByChat([row('ws', 'parent', 2), row('other', 'parent', 1), row('ws', 'idle', 0)])
  expect(map[orchestratingKey('ws', 'parent')]).toBe(2)
  expect(map[orchestratingKey('other', 'parent')]).toBe(1)
  expect(map[orchestratingKey('ws', 'idle')]).toBeUndefined()
})

test('the next snapshot replaces the list, and older hosts mark nothing', () => {
  expect(workingChildrenByChat([])).toEqual({})
  expect(workingChildrenByChat(undefined)).toEqual({})
  expect(workingChildrenByChat(null)).toEqual({})
})

test('the label counts chats and disappears at zero', () => {
  expect(orchestratingLabel(1)).toBe('Orchestrating: 1 chat working')
  expect(orchestratingLabel(2)).toBe('Orchestrating: 2 chats working')
  expect(orchestratingLabel(0)).toBeNull()
})

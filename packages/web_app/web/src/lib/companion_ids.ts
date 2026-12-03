/// The built-in workspace holding every companion's thread and memory. It is
/// not a user workspace (Revision R4): it never appears in a workspace list,
/// switcher, picker or count, and is never the selected workspace.
export const COMPANIONS_WORKSPACE_ID = 'verde-companions'

/// User workspaces only.
export function userWorkspaces<T extends { workspace_id: string }>(rows: readonly T[]): T[] {
  return rows.filter((row) => row.workspace_id !== COMPANIONS_WORKSPACE_ID)
}

/// A selection candidate, or null for the Companions workspace.
export const selectableWorkspaceId = (id: string | null | undefined): string | null =>
  id && id !== COMPANIONS_WORKSPACE_ID ? id : null

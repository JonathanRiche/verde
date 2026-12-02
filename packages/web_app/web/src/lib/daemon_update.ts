// An older Verde background service (session daemon) can keep running on the
// host after Verde is updated: it upgrades itself only once its terminals and
// running turns finish, so features it predates answer `method_not_found`.

/// One line shown instead of a raw `method_not_found` for those features.
export const DAEMON_UPDATE_NEEDED =
  'Needs the updated Verde background service on the host. It restarts when its terminals and turns finish, or use Restart now in the desktop app.'

/// The daemon does not know the method: it predates the feature.
export function isUnknownMethod(code: string | undefined): boolean {
  return code === 'method_not_found' || code === 'unsupported' || code === 'unknown_method'
}

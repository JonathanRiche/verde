import Foundation
import Observation

/// The shell's stored choices: the list's filter, the companion shortcuts and the hidden list column.
/// `@AppStorage` also draws its view again when none of these changed, for instance when iOS stores a
/// setting of its own, and drawing the shell again draws every screen in it. This announces only a
/// choice that is really different.
@MainActor @Observable
final class ShellPreferences {
    static let shared = ShellPreferences()

    private struct Stored: Equatable {
        var filterDevice = "", filterWorkspaceHost = "", filterWorkspaceID = ""
        var shortcutData = Data()
        var sidebarCollapsed = false

        init(_ defaults: UserDefaults) {
            filterDevice = defaults.string(forKey: Key.device) ?? ""
            filterWorkspaceHost = defaults.string(forKey: Key.workspaceHost) ?? ""
            filterWorkspaceID = defaults.string(forKey: Key.workspaceID) ?? ""
            shortcutData = defaults.data(forKey: CompanionShortcuts.key) ?? Data()
            sidebarCollapsed = defaults.bool(forKey: Key.sidebarCollapsed)
        }
    }

    private enum Key {
        static let device = "chatList.device"
        static let workspaceHost = "chatList.workspaceHost"
        static let workspaceID = "chatList.workspaceID"
        static let sidebarCollapsed = "layout.sidebar.collapsed"
    }

    private var stored: Stored
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var observer: NSObjectProtocol?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        stored = Stored(defaults)
        // The companions screen stores the shortcuts too. Posted on the thread that stored something, which
        // must not wait for the main thread here (it would with `queue: .main`).
        observer = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: nil) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.reload() }
            } else {
                DispatchQueue.main.async { self?.reload() }
            }
        }
    }

    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    /// The list's filter. Empty strings mean All.
    var filterDevice: String {
        get { stored.filterDevice }
        set { set(\.filterDevice, newValue, Key.device) }
    }
    var filterWorkspaceHost: String {
        get { stored.filterWorkspaceHost }
        set { set(\.filterWorkspaceHost, newValue, Key.workspaceHost) }
    }
    var filterWorkspaceID: String {
        get { stored.filterWorkspaceID }
        set { set(\.filterWorkspaceID, newValue, Key.workspaceID) }
    }
    var shortcutData: Data {
        get { stored.shortcutData }
        set { set(\.shortcutData, newValue, CompanionShortcuts.key) }
    }
    /// The user hid the list column (for a full-width diff or terminal).
    var sidebarCollapsed: Bool {
        get { stored.sidebarCollapsed }
        set { set(\.sidebarCollapsed, newValue, Key.sidebarCollapsed) }
    }

    private func set<Value: Equatable>(_ choice: WritableKeyPath<Stored, Value>, _ value: Value, _ key: String) {
        guard stored[keyPath: choice] != value else { return }
        stored[keyPath: choice] = value
        defaults.set(value, forKey: key)
    }

    private func reload() {
        let next = Stored(defaults)
        if next != stored { stored = next }
    }
}

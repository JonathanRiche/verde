import Foundation
import Observation
import SwiftUI
import UIKit
import UserNotifications

/// Downloads as the app's screens use them. The core decides what happens to a download and publishes
/// it (`CoreViewStore.downloads`); this hands over what the user asked for and what an earlier launch
/// left, keeps the finished file until the user has taken it, and tells them when no screen can.
@MainActor
final class DownloadCenter {
    private let downloads: Downloads?
    /// Weak, because a later core may reuse the address of one that is gone.
    private struct Core { weak var host: CoreHost? }
    /// The core each host's saved downloads were handed to.
    private var restored: [String: Core] = [:]
    /// The core each download of this launch was started in: `restore` must not hand it over again.
    private var started: [String: Core] = [:]
    private var states: [String: DownloadState] = [:]
    private var watching: [String: Int] = [:]
    private var screens: [String: Int] = [:]
    private let notify: (DownloadNotice) -> Void

    init(_ downloads: Downloads?, notify: @escaping (DownloadNotice) -> Void = DownloadNotice.post) {
        self.downloads = downloads
        self.notify = notify
    }

    /// The newest download of a file; one the user cancelled is as good as none.
    static func current(_ view: DownloadsView?, path: String?) -> Download? {
        guard let path else { return nil }
        return view?.items.last { $0.path == path && $0.state != .cancelled }
    }

    // MARK: Intents

    /// Starts a download of `path`; returns why it was refused.
    func start(_ hostID: String, host: CoreHost, path: String) async -> String? {
        guard let downloads else { return FileProblem.unavailable.detail }
        let id = UUID().uuidString.lowercased()
        let record = DownloadRecord(id: id, path: path, transport: .system, created: Date())
        started[id] = Core(host: host)
        do { try downloads.files.create(hostID, record) }
        catch { return FileProblem.of("storage_unavailable", limit: 0).detail }
        let refused = await perform(host) { intent in
            .download_start(EventDownloadStart(now_ms: 0, wall_time_ms: 0, intent_id: intent, download_id: id, path: path, transport: .system))
        }
        // The ID is new and only this call uses it, so a refusal, `busy` included, means it never began.
        if refused != nil { downloads.files.delete(hostID, id) }
        return refused
    }

    func retry(_ hostID: String, host: CoreHost, _ item: Download) async -> String? {
        guard let downloads else { return FileProblem.unavailable.detail }
        // A failure with nothing to continue from removed the record along with the bytes.
        if downloads.files.record(hostID, item.download_id) == nil {
            do { try downloads.files.create(hostID, DownloadRecord(id: item.download_id, path: item.path, transport: item.transport, created: Date())) }
            catch { return FileProblem.of("storage_unavailable", limit: 0).detail }
        }
        return await perform(host) { intent in
            .download_retry(EventDownloadRetry(now_ms: 0, wall_time_ms: 0, intent_id: intent, download_id: item.download_id))
        }
    }

    /// Ends a download, or lets go of a finished or failed one. Its private file is deleted either way.
    func remove(_ host: CoreHost, _ item: Download) async {
        if ![.finished, .failed, .cancelled].contains(item.state) {
            _ = await perform(host) { intent in
                .download_cancel(EventDownloadCancel(now_ms: 0, wall_time_ms: 0, intent_id: intent, download_id: item.download_id))
            }
        }
        _ = await perform(host) { intent in
            .download_dismiss(EventDownloadDismiss(now_ms: 0, wall_time_ms: 0, intent_id: intent, download_id: item.download_id))
        }
    }

    private func perform(_ host: CoreHost, _ event: (String) -> Event) async -> String? {
        let intent = UUID().uuidString
        do { return try await host.perform(event(intent), intent: intent)?.message }
        catch { return FileProblem.unavailable.detail }
    }

    /// The finished private file.
    func file(_ hostID: String, _ item: Download) -> URL? {
        guard item.state == .finished, let url = downloads?.files.part(hostID, item.download_id),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    // MARK: Hosts

    /// A host's projection changed: continue its saved downloads once per core, or delete them when the
    /// pairing they belong to is over.
    func hostChanged(_ hostID: String, auth: String?, host: CoreHost?) {
        guard let downloads, let auth else { return }
        if HostsModel.wiped.contains(auth) || auth == "repair_required" {
            if restored.removeValue(forKey: hostID) != nil || downloads.files.hosts().contains(hostID) { downloads.executor(hostID).forget() }
        } else if auth == "paired", let host, restored[hostID]?.host !== host {
            restored[hostID] = Core(host: host)
            Task { await restore(hostID, host, downloads) }
        }
    }

    private func restore(_ hostID: String, _ host: CoreHost, _ downloads: Downloads) async {
        for (record, resume) in await downloads.executor(hostID).restore() {
            guard restored[hostID]?.host === host else { return }
            if started[record.id]?.host === host { continue }
            let intent = UUID().uuidString
            let refused = try? await host.perform(.download_start(EventDownloadStart(now_ms: 0, wall_time_ms: 0, intent_id: intent,
                download_id: record.id, path: record.path, transport: record.transport, resume: resume)), intent: intent)
            // Anything else (too many, not connected yet) is tried again at the next launch.
            if refused?.code == "invalid_path" { downloads.files.delete(hostID, record.id) }
        }
    }

    func hostRemoved(_ hostID: String) {
        restored[hostID] = nil
        downloads?.executor(hostID).forget()
    }

    /// The saved hosts are known: files of any other host belong to nobody.
    func hostsLoaded(_ known: [String]) {
        guard let downloads else { return }
        for host in downloads.files.hosts() where !known.contains(host) { downloads.executor(host).forget() }
    }

    // MARK: Results nobody is looking at

    /// A file screen the user is looking at shows the result itself.
    func watch(_ hostID: String, _ path: String) { watching[hostID + "\n" + path, default: 0] += 1 }
    func unwatch(_ hostID: String, _ path: String) { watching[hostID + "\n" + path, default: 1] -= 1 }

    /// A file screen exists, also behind another one or while verde is in the background.
    func opened(_ hostID: String, _ path: String) { screens[hostID + "\n" + path, default: 0] += 1 }
    func closed(_ hostID: String, _ path: String) { screens[hostID + "\n" + path, default: 1] -= 1 }
    func isOpen(_ hostID: String, _ path: String) -> Bool { (screens[hostID + "\n" + path] ?? 0) > 0 }

    func changed(_ hostID: String, _ view: DownloadsView?) {
        for item in view?.items ?? [] {
            let before = states.updateValue(item.state, forKey: item.download_id)
            // Only what ended just now: a file that waited since the last launch was announced then.
            guard let before, before != item.state, before != .finished, before != .failed,
                  item.state == .finished || item.state == .failed,
                  (watching[hostID + "\n" + item.path] ?? 0) <= 0 else { continue }
            notify(DownloadNotice(hostID: hostID, downloadID: item.download_id, name: (item.path as NSString).lastPathComponent,
                                  failure: item.state == .failed ? item.error?.message ?? "" : nil))
        }
    }

    /// Where a tapped notice leads, or nil when the download is gone. One that can't be retried has no
    /// record any more, only its row.
    func path(_ target: DownloadTarget, view: DownloadsView?) -> String? {
        downloads?.files.record(target.hostID, target.downloadID)?.path ?? view?.items.first { $0.download_id == target.downloadID && $0.state != .cancelled }?.path
    }
}

/// The download a tapped notice is about. IDs only; the path stays in verde's own files.
struct DownloadTarget: Equatable {
    static let key = "verde_download"
    var hostID: String
    var downloadID: String

    static func parse(_ userInfo: [AnyHashable: Any]) -> DownloadTarget? {
        guard let value = userInfo[key] as? [String: String], let host = value["host"], let id = value["id"],
              HostsModel.validID(host), HostsModel.validID(id) else { return nil }
        return DownloadTarget(hostID: host, downloadID: id)
    }
}

/// Says that a download ended while its screen was closed. iOS shows it as a banner also while verde is
/// open. Never asks for permission: without it, the file still waits on its screen.
struct DownloadNotice: Equatable {
    var hostID: String
    var downloadID: String
    var name: String
    /// Why it stopped, or nil when the file is ready.
    var failure: String?

    /// With app lock on, the lock screen doesn't name the file.
    func content(hidden: Bool) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        let name = hidden || name.isEmpty ? "The file" : name
        content.title = failure == nil ? "Download finished" : "Download stopped"
        content.body = failure.map { $0.isEmpty ? "\(name): open it in verde to continue." : "\(name): \($0)" } ?? "\(name) is ready to share or save."
        content.userInfo = [DownloadTarget.key: ["host": hostID, "id": downloadID]]
        return content
    }

    /// Whether app lock is on. Settings that can't be read count as on.
    private static func hidesNames() -> Bool {
        do {
            guard let saved = try KeychainStorage().get(AppLock.key) else { return false }
            return try JSONDecoder().decode(LockSettings.self, from: saved).enabled
        } catch { return true }
    }

    static func post(_ notice: DownloadNotice) {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .authorized else { return }
            center.add(UNNotificationRequest(identifier: "download-" + notice.downloadID, content: notice.content(hidden: hidesNames()), trigger: nil))
        }
    }
}

// MARK: - File screen

/// "12 MB of 94 MB · 13%", as on Android.
func downloadAmount(_ received: Int64, _ total: Int64?) -> String {
    let got = entrySize(UInt64(max(0, received)))
    guard let total, total > 0 else { return got }
    return "\(got) of \(entrySize(UInt64(total))) · \(min(100, max(0, received) * 100 / total))%"
}

/// One line on where a download stands, in Android's words.
func downloadStatusText(_ item: Download) -> String {
    let amount = item.total != nil ? " · " + downloadAmount(item.received, item.total) : ""
    let waiting: String?
    switch item.waiting_for {
    case .network: waiting = "Waiting for a network connection"
    case .host: waiting = "Waiting for the host"
    case .app: waiting = "Paused until verde is open"
    case .queue: waiting = "Waiting for other downloads"
    case nil: waiting = nil
    }
    switch item.state {
    case .waiting: return (waiting ?? "Starting the download") + amount
    case .downloading: return "Downloading" + amount
    case .reconnecting: return (waiting ?? "Reconnecting") + amount
    case .finished: return "Downloaded" + (item.total.map { " · " + entrySize(UInt64(max(0, $0))) } ?? "")
    case .failed: return item.error?.message ?? "Couldn't download the file"
    case .cancelled: return "Cancelled"
    }
}

/// A second line where the user should know or do something.
func downloadDetailText(_ item: Download) -> String? {
    switch item.state {
    case .failed: return item.can_resume && item.error?.retryable == true ? "\(downloadAmount(item.received, item.total)) is saved. Retry continues from there." : nil
    case .finished: return "The file is kept in verde until you share or save it, for up to 7 days."
    case .cancelled: return nil
    default: return item.transport == .app ? "Keep verde open. If you leave, the download pauses and continues when you return." : nil
    }
}

/// One strip above the file: how far its download is, with Cancel; why it stopped, with Retry; or the
/// finished file, with Share.
struct DownloadBanner: View {
    let item: Download
    let retry: () -> Void
    let share: () -> Void
    let remove: () -> Void

    private var failed: Bool { item.state == .failed }
    private var running: Bool { !failed && item.state != .finished }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(downloadStatusText(item)).font(VerdeTheme.ui(13)).monospacedDigit()
                        .foregroundStyle(failed ? VerdeTheme.danger : VerdeTheme.muted)
                        .accessibilityIdentifier("file-download-status")
                    if let detail = downloadDetailText(item) {
                        Text(detail).font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.muted)
                    }
                }
                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                if failed, item.error?.retryable == true { action("Retry", "Retry download", "file-download-retry", retry) }
                if item.state == .finished { action("Share", "Share or save the downloaded file", "file-download-share", share) }
                action(running ? "Cancel" : failed ? "Dismiss" : "Delete",
                       running ? "Cancel download" : failed ? "Dismiss download" : "Delete the downloaded file", "file-download-remove", remove)
            }
            if running {
                Group {
                    if let total = item.total, total > 0 { ProgressView(value: Double(min(max(0, item.received), total)), total: Double(total)) }
                    else { ProgressView().progressViewStyle(.linear) }
                }
                .tint(VerdeTheme.accent)
                .accessibilityLabel("Download progress")
                .accessibilityValue(downloadStatusText(item))
                .accessibilityAddTraits(.updatesFrequently)
                .accessibilityIdentifier("file-download-progress")
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 6).frame(minHeight: 36)
        .background(VerdeTheme.alternate)
        .accessibilityElement(children: .contain).accessibilityIdentifier("file-download")
        .onChange(of: item.state) { _, state in
            guard state == .failed || state == .finished else { return }
            UIAccessibility.post(notification: .announcement, argument: downloadStatusText(item))
        }
    }

    private func action(_ title: String, _ label: String, _ identifier: String, _ run: @escaping () -> Void) -> some View {
        Button(title, action: run).font(VerdeTheme.ui(13, bold: true)).minTarget().hoverEffect()
            .accessibilityLabel(label).accessibilityIdentifier(identifier)
    }
}

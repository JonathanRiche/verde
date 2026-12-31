import Foundation
import Observation
import SwiftUI
import UIKit
import UserNotifications

/*
 * I-10 notification handling. The extension decrypts and routes (`userInfo["verde"]`); the app
 * registers categories, decides foreground presentation, forwards pushes to the host's core
 * (`push_received`) and turns taps and actions into navigation plus a hand-off to the chat.
 * Approve/Deny/Reply open the app (after Face ID/passcode): the core only talks to a host while
 * the app is in the foreground, and an approval needs the open thread's `call_id`.
 */

/// One notification interaction, parsed from the extension's routing dictionary.
struct PushTarget: Equatable, Sendable {
    enum Action: Equatable, Sendable { case open, approve, deny, reply(String), question, answer(QuickAnswer) }

    static let maxID = 256

    var hostID: String
    var workspaceID: String?
    var threadID: String?
    var turnID: String?
    var kind: String
    var action: Action
    /// R9.4: the companion the notification is shown as (its own turn, or a crew chat reporting
    /// to it). Opening it shows that companion's chat; the thread ids stay for Approve/Deny/Reply.
    var companionID: String? = nil
    /// The request Approve/Deny answers. Without one they only open the chat.
    var callID: String? = nil
    /// The browser sign-in a tap shows. Showing it is all that a notification can do.
    var signInRequestID: String? = nil

    /// Where an Open goes: the companion's chat when shown as one, else the thread.
    var opensCompanion: String? { action == .open ? companionID : nil }

    /// `host/workspace/thread`, also the notification's `threadIdentifier`.
    var threadKey: String? {
        guard let workspaceID, let threadID else { return nil }
        return [hostID, workspaceID, threadID].joined(separator: "/")
    }

    /// nil for anything the extension didn't decrypt (the generic placeholder) or that is malformed.
    static func parse(_ userInfo: [AnyHashable: Any], action identifier: String, text: String? = nil) -> PushTarget? {
        guard let route = userInfo[PushUserInfo.root] as? [String: Any] else { return nil }
        func id(_ key: String) -> String? {
            guard let value = route[key] as? String, !value.isEmpty, value.utf8.count <= maxID,
                  !value.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }) else { return nil }
            return value
        }
        guard let host = id(PushUserInfo.host), let kind = id(PushUserInfo.kind) else { return nil }
        var target = PushTarget(hostID: host, workspaceID: id(PushUserInfo.workspace), threadID: id(PushUserInfo.thread),
                                turnID: id(PushUserInfo.turn), kind: kind, action: .open)
        target.companionID = id(PushUserInfo.companion)
        target.callID = id(PushUserInfo.call)
        if kind == "sign_in" {
            target.signInRequestID = id(PushUserInfo.signIn)
            target.workspaceID = nil
            target.threadID = nil
            return target
        }
        if target.workspaceID == nil || target.threadID == nil { target.workspaceID = nil; target.threadID = nil }
        guard target.threadKey != nil else { return target }
        if kind == "input_needed", let card = id(PushUserInfo.question) {
            target.action = .question
            if PushCategory.answerActions.contains(identifier), let option = id(identifier),
               let prompt = id(PushUserInfo.prompt), let workspace = target.workspaceID,
               let thread = target.threadID, let turn = target.turnID {
                target.action = .answer(QuickAnswer(workspace: workspace, thread: thread, turn: turn,
                                                   cardID: card, promptID: prompt, optionID: option,
                                                   expires: .now.advanced(by: .seconds(60))))
            }
            return target
        }
        switch identifier {
        case PushCategory.approveAction where target.turnID != nil && target.callID != nil: target.action = .approve
        case PushCategory.denyAction where target.turnID != nil && target.callID != nil: target.action = .deny
        case PushCategory.replyAction:
            let reply = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !reply.isEmpty { target.action = .reply(reply) }
        default: break
        }
        return target
    }

    static func categories() -> Set<UNNotificationCategory> {
        let approve = UNNotificationAction(identifier: PushCategory.approveAction, title: "Approve",
                                           options: [.authenticationRequired, .foreground])
        let deny = UNNotificationAction(identifier: PushCategory.denyAction, title: "Deny",
                                        options: [.authenticationRequired, .destructive, .foreground])
        let reply = UNTextInputNotificationAction(identifier: PushCategory.replyAction, title: "Reply",
                                                  options: [.authenticationRequired, .foreground],
                                                  textInputButtonTitle: "Send", textInputPlaceholder: "Reply to the agent")
        let open = UNNotificationAction(identifier: PushCategory.openAction, title: "Open", options: [.foreground])
        var categories: Set<UNNotificationCategory> = [
            UNNotificationCategory(identifier: PushCategory.approval, actions: [approve, deny], intentIdentifiers: []),
            UNNotificationCategory(identifier: PushCategory.approvalOpen, actions: [deny, open], intentIdentifiers: []),
            UNNotificationCategory(identifier: PushCategory.reply, actions: [reply], intentIdentifiers: []),
            UNNotificationCategory(identifier: PushCategory.open, actions: [], intentIdentifiers: []),
        ]
        func register(_ category: String, titles: [String]) {
            let actions = zip(PushCategory.answerActions, titles).map { id, title in
                UNNotificationAction(identifier: id, title: title, options: [.authenticationRequired, .foreground])
            }
            categories.insert(UNNotificationCategory(identifier: category, actions: actions, intentIdentifiers: []))
        }
        register(PushCategory.yesNo, titles: ["Yes", "No"])
        for count in 1...PushCategory.answerActions.count {
            register(PushCategory.numbered(count), titles: (1...count).map { "Option \($0)" })
        }
        return categories
    }
}

/// The chat on screen, readable from the notification delegate's thread.
final class VisibleThread: @unchecked Sendable {
    static let shared = VisibleThread()
    private let lock = NSLock()
    /// More than one on wide windows, where Moss sits beside a chat.
    private var keys: [String] = []
    var current: [String] { lock.lock(); defer { lock.unlock() }; return keys }
    func set(_ value: [String]) { lock.lock(); keys = value; lock.unlock() }
}

/// Notification interactions waiting for the UI, and forwarding to the host cores.
@MainActor @Observable
final class PushInbox {
    static let shared = PushInbox()
    private(set) var pending: PushTarget?
    /// A tapped download notice, waiting for the UI.
    private(set) var download: DownloadTarget?
    /// Forwards a delivered push to its host's core (`push_received`).
    @ObservationIgnored var forward: ((PushTarget) -> Void)?

    func received(_ target: PushTarget) { forward?(target) }
    func open(_ target: PushTarget) { pending = target }
    func open(_ target: DownloadTarget) { download = target }
    func takeDownload() -> DownloadTarget? {
        defer { download = nil }
        return download
    }
    func take() -> PushTarget? {
        defer { pending = nil }
        return pending
    }
}

/// Browser sign-ins (`SignInPrompt.key`) listed while verde is in front and unlocked. The sheet
/// already asked about them, so their notifications stay away.
enum VisibleSignIns {
    static let shared = VisibleThread()
}

/// Delivered browser sign-in notices with nothing left to say: verde asked about that browser
/// itself, or the browser gave up.
enum SignInNotices {
    static let lifetime: TimeInterval = 3 * 60

    static func done(_ delivered: [QuestionNotices.Delivered], listed: Set<String>, now: Date) -> [String] {
        delivered.compactMap { notice in
            guard let route = notice.userInfo[PushUserInfo.root] as? [String: Any], (route[PushUserInfo.kind] as? String) == "sign_in" else { return nil }
            let key = signInKey(route[PushUserInfo.host] as? String ?? "", route[PushUserInfo.signIn] as? String ?? "")
            return listed.contains(key) || now.timeIntervalSince(notice.date) >= lifetime ? notice.identifier : nil
        }
    }

    static func remove(listed: Set<String>) {
        UNUserNotificationCenter.current().getDeliveredNotifications { notifications in
            let ids = done(notifications.map { .init(identifier: $0.request.identifier, userInfo: $0.request.content.userInfo, date: $0.date) },
                           listed: listed, now: .now)
            if !ids.isEmpty { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids) }
        }
    }
}

/// Foreground presentation: a push for the chat or the sign-in already on screen is not shown again.
/// A question gets the app's own cue instead of a banner, except with app lock on (`hidden`), when
/// the cue may have to wait. A notification written before the lock came on (`title` still names
/// something) is not shown at all.
func presentationOptions(for target: PushTarget?, visible: [String], hidden: Bool = false,
                         title: String = PushPrivacy.title) -> UNNotificationPresentationOptions {
    if let key = target?.threadKey, visible.contains(key) { return [] }
    if let target, let id = target.signInRequestID, visible.contains(signInKey(target.hostID, id)) { return [] }
    if hidden { return target == nil || title == PushPrivacy.title ? [.banner, .list, .sound] : [] }
    if target?.action == .question { return [.list, .sound] }
    return [.banner, .list, .sound]
}

extension PushPrivacy {
    /// Delivered notifications that still say what they are about.
    static func revealing(_ delivered: [(identifier: String, title: String, userInfo: [AnyHashable: Any])]) -> [String] {
        delivered.filter { $0.userInfo[PushUserInfo.root] is [String: Any] && $0.title != title }.map(\.identifier)
    }

    /// App lock was just turned on: takes them off the lock screen. What they were about is still in the app.
    static func removeRevealing() {
        UNUserNotificationCenter.current().getDeliveredNotifications { notifications in
            let ids = revealing(notifications.map { ($0.request.identifier, $0.request.content.title, $0.request.content.userInfo) })
            if !ids.isEmpty { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids) }
        }
    }
}

/// Delivered "Needs you" notices (`input_needed` with a `question_id`) whose question closed
/// elsewhere, like Android's `cancelClosedQuestions`. Their quick answers would be rejected.
enum QuestionNotices {
    struct Delivered {
        let identifier: String
        let userInfo: [AnyHashable: Any]
        let date: Date
    }

    /// Identifiers of `host`'s question notices that `isClosed` retires. Other hosts, other kinds
    /// and notices delivered at or after `deliveredBefore` (newer than the read) stay.
    static func closed(_ delivered: [Delivered], host: String, deliveredBefore: Date = .distantFuture,
                       isClosed: (String) -> Bool) -> [String] {
        delivered.compactMap { notice in
            guard notice.date < deliveredBefore,
                  let route = notice.userInfo[PushUserInfo.root] as? [String: Any],
                  (route[PushUserInfo.host] as? String) == host,
                  (route[PushUserInfo.kind] as? String) == "input_needed",
                  let question = route[PushUserInfo.question] as? String, !question.isEmpty,
                  isClosed(question) else { return nil }
            return notice.identifier
        }
    }

    /// Removes `host`'s delivered question notices whose question `isClosed` reports closed.
    static func remove(host: String, deliveredBefore: Date = .distantFuture,
                       isClosed: @escaping @Sendable (String) -> Bool) {
        UNUserNotificationCenter.current().getDeliveredNotifications { notifications in
            let delivered = notifications.map {
                Delivered(identifier: $0.request.identifier, userInfo: $0.request.content.userInfo, date: $0.date)
            }
            let ids = closed(delivered, host: host, deliveredBefore: deliveredBefore, isClosed: isClosed)
            if !ids.isEmpty { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids) }
        }
    }
}

final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationDelegate()

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let target = PushTarget.parse(notification.request.content.userInfo, action: UNNotificationDefaultActionIdentifier)
        if let target { Task { @MainActor in PushInbox.shared.received(target) } }
        completionHandler(presentationOptions(for: target, visible: VisibleThread.shared.current + VisibleSignIns.shared.current,
                                              hidden: SharedKeychain.hidesContent(), title: notification.request.content.title))
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let text = (response as? UNTextInputNotificationResponse)?.userText
        if response.actionIdentifier != UNNotificationDismissActionIdentifier,
           let target = PushTarget.parse(response.notification.request.content.userInfo, action: response.actionIdentifier, text: text) {
            Task { @MainActor in
                PushInbox.shared.received(target)
                PushInbox.shared.open(target)
            }
        }
        if response.actionIdentifier == UNNotificationDefaultActionIdentifier,
           let target = DownloadTarget.parse(response.notification.request.content.userInfo) {
            Task { @MainActor in PushInbox.shared.open(target) }
        }
        completionHandler()
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    /// Set by `VerdeApp` before launch completes.
    @MainActor static var registry: PushRegistry?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // The delegate must be set before launch returns to receive the launching action.
        let center = UNUserNotificationCenter.current()
        center.delegate = NotificationDelegate.shared
        center.setNotificationCategories(PushTarget.categories())
        // Transfers that iOS ran meanwhile report as soon as their session exists again.
        Downloads.shared?.system.restore()
        return true
    }

    /// iOS finished transfers, or must ask whether to trust the server, while verde was away.
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard let downloads = Downloads.shared else { completionHandler(); return }
        downloads.system.wake(identifier, completion: completionHandler)
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Self.registry?.deviceToken(deviceToken)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        // Retried on the next launch or foreground; the error is not logged.
    }
}

// MARK: - Chat hand-off

extension Notification.Name {
    /// A notification hand-off is waiting for the chat that may already be on screen.
    static let verdeChatHandoff = Notification.Name("dev.verdeai.app.chatHandoff")
}

/// Approve/Deny from a notification, waiting for its chat screen.
enum ApprovalHandoff {
    /// The one request the notification was shown for. Without both ids nothing is answered.
    struct Request: Equatable {
        var decision: ApprovalDecision
        var turnID: String?
        var callID: String?
    }
    private static var pending: [String: Request] = [:]
    private static func key(_ host: String?, _ workspace: String, _ thread: String) -> String {
        (host ?? "") + "\u{0}" + workspace + "\u{0}" + thread
    }
    static func put(host: String?, workspace: String, thread: String, _ request: Request) { pending[key(host, workspace, thread)] = request }
    static func take(host: String?, workspace: String, thread: String) -> Request? { pending.removeValue(forKey: key(host, workspace, thread)) }
    static func clear() { pending.removeAll() }
}

extension TranscriptModel {
    /// The request this (now focused) thread waits with, or nil when none shows up in time.
    func openApproval(wait: Duration = .seconds(10)) async -> ChatApproval? {
        let deadline = ContinuousClock.now.advanced(by: wait)
        while !closed, ContinuousClock.now < deadline {
            if let view = thread, !view.stale, let approval = view.approval, approval.resolution != "pending" { return approval }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }

    /// Waits for this (now focused) thread's approval and answers it only when it belongs to the
    /// notified turn and is the notified request. Otherwise nothing is answered, and the chat says so.
    /// Returns whether a decision was sent.
    func decideFromNotification(_ request: ApprovalHandoff.Request, wait: Duration = .seconds(60)) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: wait)
        /// Since when the loaded turn has no open request. It can take a moment to show one.
        var quiet: ContinuousClock.Instant?
        while !closed, ContinuousClock.now < deadline {
            if let view = thread {
                if let approval = view.approval {
                    guard approval.turn_id == request.turnID, approval.call_id == request.callID else {
                        approvals.missed(gone: true)
                        return false
                    }
                    if approval.resolution != "pending" { return approvals.decide(approval, request.decision) }
                } else if !view.stale {
                    // That turn moved on, or its request was answered elsewhere.
                    let since = quiet ?? ContinuousClock.now
                    quiet = since
                    if since.duration(to: .now) > .seconds(5) {
                        approvals.missed(gone: true)
                        return false
                    }
                }
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        if !closed { approvals.missed(gone: false) }
        return false
    }
}

// MARK: - Settings

struct NotificationSettingsSection: View {
    let registry: PushRegistry
    var lockOn = false
    @Environment(\.openURL) private var openURL

    var body: some View {
        // S50: no section at all when this build can't do push (nothing to act on).
        if registry.available { section }
    }

    private var section: some View {
        TitledSection("Notifications") {
            do {
                switch registry.authorization {
                case .authorized:
                    LabeledContent("Notifications", value: "On")
                case .notDetermined:
                    Button("Turn on notifications") { Task { await registry.requestPermission() } }
                case .denied:
                    Button("Allow notifications in iOS Settings") {
                        if let url = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(url) }
                    }
                }
                if lockOn {
                    Text("App lock is on, so notifications only say “\(PushPrivacy.title)”.")
                        .font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.muted).textSelection(.enabled)
                }
                Text("Get notified when an agent needs approval or input, or finishes. Content is end-to-end encrypted from your host.")
                    .font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.muted)
            }
        }
        .task { await registry.refresh() }
    }
}

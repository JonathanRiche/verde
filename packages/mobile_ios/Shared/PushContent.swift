import Foundation
import UserNotifications
import VerdeClient

// Shared by the app and the notification service extension (I-10). The extension decrypts the
// relay's `ciphertext` with the core's pure `vc_push_open` and replaces the placeholder alert.
// Envelopes, key records and decrypted content are never logged.

/// `vc_push_open` request. `record_base64` is the unmodified `vc/1/<host_id>/push` value.
struct PushOpenInput: Encodable {
    struct Key: Encodable {
        var host_id: String
        var record_base64: String
    }
    var api_version: UInt32 = 1
    var envelope: String
    var keys: [Key]
    var recent: [String]? = nil
}

/// The fields of the core's `PushNotification` model the platform needs.
struct PushModel: Decodable, Equatable {
    var opened: Bool
    var update_required: Bool
    var error: String?
    var host_id: String?
    var workspace_id: String?
    var thread_id: String?
    var turn_id: String?
    var kind: String
    var channel: String
    var title: String
    var body: String
    var deep_link: String
    var actions: [String]
    var dedupe_key: String?
    /// The companion that sent it (core `PushNotification.companion`); its avatar becomes the sender picture.
    var companion: PushSender?
    var question_id: String?
    struct Choice: Decodable, Equatable {
        let id: String
        let option_id: String
        let label: String
    }
    var quick_answers: [Choice]?
    /// The request an approval is about; nil from an older host.
    var call_id: String?
    /// Kind `sign_in`: the browser's request to show. Such a notification only opens it.
    var sign_in_request_id: String?
}

enum PushDecrypt {
    /// Decrypt and payload failures return the core's generic model; only a malformed
    /// request (or core failure) throws.
    static func open(_ input: PushOpenInput) throws -> PushModel {
        let request = try JSONEncoder().encode(input)
        var output = vc_buf(ptr: nil, len: 0)
        defer { vc_buf_free(output) }
        let status = request.withUnsafeBytes { bytes in
            vc_push_open(bytes.bindMemory(to: UInt8.self).baseAddress, request.count, &output)
        }
        guard status == 0, let pointer = output.ptr else { throw PushDecryptError.status(status) }
        return try JSONDecoder().decode(PushModel.self, from: Data(bytes: pointer, count: output.len))
    }
}

enum PushDecryptError: Error { case status(Int32) }

/// Notification categories and actions (registered by the app, chosen by the extension).
enum PushCategory {
    static let approval = "verde.approval"
    /// The notification doesn't show the whole request: Deny and Open, no Approve.
    static let approvalOpen = "verde.approval.open"
    static let reply = "verde.reply"
    static let open = "verde.open"
    static let approveAction = "verde.approve"
    static let denyAction = "verde.deny"
    static let openAction = "verde.open"
    static let replyAction = "verde.reply"
    static let yesNo = "verde.question.yesNo"
    static let answerActions = ["verde.answer.1", "verde.answer.2", "verde.answer.3"]
    static func numbered(_ count: Int) -> String { "verde.question.\(count)" }

    /// The core lists the allowed actions; approvals win over reply.
    static func identifier(for actions: [String]) -> String {
        if actions.contains("deny") { return actions.contains("approve") ? approval : approvalOpen }
        if actions.contains("reply") { return reply }
        return open
    }
}

/// Keys of the routing dictionary the extension stores under `userInfo["verde"]`.
enum PushUserInfo {
    static let root = "verde"
    static let ciphertext = "ciphertext"
    static let host = "host_id"
    static let workspace = "workspace_id"
    static let thread = "thread_id"
    static let turn = "turn_id"
    static let call = "call_id"
    static let question = "question_id"
    static let prompt = "prompt_id"
    static let kind = "kind"
    static let deepLink = "deep_link"
    static let dedupe = "dedupe_key"
    /// R9.4: the companion the push is shown as; a tap opens its chat, not `thread_id`.
    static let companion = "companion_id"
    static let signIn = "sign_in_request_id"
}

/// What a notification says while app lock is on: no name, title, question or answer.
enum PushPrivacy {
    static let title = "Verde needs you"
}

enum PushContentBuilder {
    /// The opened model for this push, or nil when there is nothing to decrypt or decryption
    /// failed (the caller then keeps the relay's placeholder alert exactly as delivered).
    static func model(userInfo: [AnyHashable: Any], records: [(host: String, record: Data)]) -> PushModel? {
        guard let envelope = userInfo[PushUserInfo.ciphertext] as? String, !envelope.isEmpty, !records.isEmpty else { return nil }
        let keys = records.map { PushOpenInput.Key(host_id: $0.host, record_base64: $0.record.base64EncodedString()) }
        guard let model = try? PushDecrypt.open(PushOpenInput(envelope: envelope, keys: keys)), model.opened,
              model.host_id != nil else { return nil }
        return model
    }

    /// Replaces the placeholder with the decrypted title, body, category and routing data. `hidden`
    /// keeps only the routing: what it is about shows once the app is unlocked, and nothing can be
    /// answered unseen.
    static func apply(_ model: PushModel, to content: UNMutableNotificationContent, hidden: Bool = false) {
        content.title = hidden ? PushPrivacy.title : model.title
        content.body = hidden ? "" : model.body
        if hidden { content.subtitle = "" }
        content.sound = .default
        content.categoryIdentifier = PushCategory.identifier(for: model.actions)
        var info = content.userInfo
        info.removeValue(forKey: PushUserInfo.ciphertext)
        var route: [String: String] = [PushUserInfo.kind: model.kind, PushUserInfo.deepLink: model.deep_link]
        route[PushUserInfo.host] = model.host_id
        route[PushUserInfo.workspace] = model.workspace_id
        route[PushUserInfo.thread] = model.thread_id
        route[PushUserInfo.turn] = model.turn_id
        route[PushUserInfo.call] = model.call_id
        route[PushUserInfo.dedupe] = model.dedupe_key
        if model.kind == "input_needed", let card = model.question_id {
            route[PushUserInfo.question] = card
            content.categoryIdentifier = PushCategory.open
            // iOS registers action titles before delivery. Number the matching labels in
            // the decrypted body for custom choices. Only IDs go in the routing dictionary.
            if !hidden, let choices = model.quick_answers, let first = choices.first,
               choices.count <= PushCategory.answerActions.count, choices.allSatisfy({ $0.id == first.id }) {
                route[PushUserInfo.prompt] = first.id
                for (action, choice) in zip(PushCategory.answerActions, choices) { route[action] = choice.option_id }
                if choices.map(\.option_id) == ["yes", "no"], choices.map(\.label) == ["Yes", "No"] {
                    content.categoryIdentifier = PushCategory.yesNo
                } else {
                    content.categoryIdentifier = PushCategory.numbered(choices.count)
                    for (index, choice) in choices.enumerated() {
                        let label = choice.label.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
                        content.body += "\n\(index + 1). \(label)"
                    }
                }
            }
        }
        if model.kind == "sign_in" {
            route[PushUserInfo.signIn] = model.sign_in_request_id
            // Open is all it offers, whatever the payload says: allowing takes a tap in verde.
            content.categoryIdentifier = PushCategory.open
        }
        if hidden { content.categoryIdentifier = PushCategory.open }
        if let companion = model.companion, companion.usable { route[PushUserInfo.companion] = companion.id }
        info[PushUserInfo.root] = route
        content.userInfo = info
        if let host = model.host_id, let workspace = model.workspace_id, let thread = model.thread_id {
            content.threadIdentifier = [host, workspace, thread].joined(separator: "/")
        }
    }

    /// The extension's whole job: decrypted content, or the original placeholder unchanged.
    static func content(for original: UNNotificationContent, hidden: Bool = false, records: () -> [(host: String, record: Data)]) -> UNNotificationContent {
        decrypted(for: original, hidden: hidden, records: records).content
    }

    /// Decrypted content and its model (nil when the placeholder stays, or when app lock hides the
    /// content: nothing may be built from the model then).
    static func decrypted(for original: UNNotificationContent, hidden: Bool, records: () -> [(host: String, record: Data)]) -> (content: UNNotificationContent, model: PushModel?) {
        guard original.userInfo[PushUserInfo.ciphertext] is String,
              let model = model(userInfo: original.userInfo, records: records()),
              let content = original.mutableCopy() as? UNMutableNotificationContent else { return (original, nil) }
        apply(model, to: content, hidden: hidden)
        return (content, hidden ? nil : model)
    }

    /// The companion to show as the sender, when the push carries a usable one.
    static func sender(_ model: PushModel?) -> PushSender? {
        guard let companion = model?.companion, companion.usable else { return nil }
        return companion
    }
}

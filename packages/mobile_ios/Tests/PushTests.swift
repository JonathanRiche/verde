import CryptoKit
import UserNotifications
import XCTest
@testable import VerdeApp

// I-10: payload decrypt + notification content, relay client (mocked URLProtocol), registration,
// token rotation, host removal and the no-relay-URL build. No network, Keychain or APNs.

/// Seals like `push_seal.zig` (X25519 + HKDF-SHA256 + ChaCha20-Poly1305) so the core opens it.
private enum Sealer {
    static func seal(_ plaintext: Data, to recipient: Curve25519.KeyAgreement.PublicKey) throws -> String {
        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let shared = try ephemeral.sharedSecretFromKeyAgreement(with: recipient)
        let okm = shared.hkdfDerivedSymmetricKey(using: SHA256.self,
            salt: ephemeral.publicKey.rawRepresentation + recipient.rawRepresentation,
            sharedInfo: Data("verde-push-v1".utf8), outputByteCount: 44).withUnsafeBytes { Data($0) }
        let header = Data([1]) + ephemeral.publicKey.rawRepresentation
        let box = try ChaChaPoly.seal(plaintext, using: SymmetricKey(data: okm.prefix(32)),
                                      nonce: try ChaChaPoly.Nonce(data: okm.suffix(12)), authenticating: header)
        return base64url(header + box.ciphertext + box.tag)
    }
    static func base64url(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
    /// The core's `vc/1/<host>/push` record for a device key bound to `runtime`.
    static func record(_ key: Curve25519.KeyAgreement.PrivateKey, runtime: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["version": 1, "runtime_id": runtime,
            "public_key": base64url(key.publicKey.rawRepresentation), "secret_key": base64url(key.rawRepresentation)])
    }
    static func payload(kind: String, runtime: String = "rt-1", title: String = "Fix the build", snippet: String = "Run the tests?") throws -> Data {
        try JSONSerialization.data(withJSONObject: ["runtime_id": runtime, "workspace_id": "ws-1", "thread_id": "th-1",
            "turn_id": "turn-1", "kind": kind, "title": title, "snippet": snippet])
    }
    /// The request is named in `approval`, never by the turn alone.
    static func approval(call: String, whole: Bool) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["runtime_id": "rt-1", "workspace_id": "ws-1", "thread_id": "th-1", "turn_id": "",
            "approval": ["turn_id": "turn-1", "call_id": call, "whole": whole] as [String: Any],
            "kind": "approval_pending", "title": "Fix the build", "snippet": "Run the tests?"] as [String: Any])
    }
}

private func placeholder(_ ciphertext: String?) -> UNMutableNotificationContent {
    let content = UNMutableNotificationContent()
    content.title = ""
    content.body = "A Verde chat needs attention"
    var info: [AnyHashable: Any] = ["aps": ["alert": "A Verde chat needs attention", "mutable-content": 1], "collapse_id": "c1"]
    if let ciphertext { info["ciphertext"] = ciphertext }
    content.userInfo = info
    return content
}

final class PushContentTests: XCTestCase {
    func testDecryptsApprovalIntoTitleBodyCategoryAndRoute() throws {
        let device = Curve25519.KeyAgreement.PrivateKey()
        let other = Curve25519.KeyAgreement.PrivateKey()
        let envelope = try Sealer.seal(try Sealer.approval(call: "2", whole: true), to: device.publicKey)
        let records = [(host: "aaa", record: try Sealer.record(other, runtime: "rt-9")),
                       (host: "alpha", record: try Sealer.record(device, runtime: "rt-1"))]
        let content = PushContentBuilder.content(for: placeholder(envelope)) { records }
        XCTAssertEqual(content.title, "Fix the build")
        XCTAssertEqual(content.body, "Needs approval: Run the tests?")
        XCTAssertEqual(content.categoryIdentifier, PushCategory.approval)
        XCTAssertEqual(content.threadIdentifier, "alpha/ws-1/th-1")
        XCTAssertNil(content.userInfo["ciphertext"], "the sealed blob is not kept")
        let route = try XCTUnwrap(content.userInfo["verde"] as? [String: String])
        XCTAssertEqual(route["host_id"], "alpha")
        XCTAssertEqual(route["turn_id"], "turn-1")
        XCTAssertEqual(route["kind"], "approval_pending")
        XCTAssertEqual(route["dedupe_key"], "alpha:turn-1:approval_pending:2")
        XCTAssertTrue(route["deep_link"]?.hasPrefix("verde://open?host_id=alpha") == true)

        let target = try XCTUnwrap(PushTarget.parse(content.userInfo, action: PushCategory.approveAction))
        XCTAssertEqual(target, PushTarget(hostID: "alpha", workspaceID: "ws-1", threadID: "th-1", turnID: "turn-1",
                                          kind: "approval_pending", action: .approve, callID: "2"))
    }

    func testApproveIsOfferedOnlyWithTheWholeRequest() throws {
        let device = Curve25519.KeyAgreement.PrivateKey()
        let records = [(host: "alpha", record: try Sealer.record(device, runtime: "rt-1"))]
        for (payload, titles, call) in [(try Sealer.approval(call: "2", whole: true), ["Approve", "Deny"], "2"),
                                        (try Sealer.approval(call: "3", whole: false), ["Deny", "Open"], "3"),
                                        (try Sealer.payload(kind: "approval_pending"), [], nil)] as [(Data, [String], String?)] {
            let content = PushContentBuilder.content(for: placeholder(try Sealer.seal(payload, to: device.publicKey))) { records }
            let category = try XCTUnwrap(PushTarget.categories().first { $0.identifier == content.categoryIdentifier })
            XCTAssertEqual(category.actions.map(\.title), titles)
            let deny = try XCTUnwrap(PushTarget.parse(content.userInfo, action: PushCategory.denyAction))
            XCTAssertEqual(deny.callID, call)
            // A host that names no request: the chat opens, nothing is answered.
            XCTAssertEqual(deny.action, call == nil ? .open : .deny)
            XCTAssertEqual(PushTarget.parse(content.userInfo, action: PushCategory.openAction)?.action, .open)
        }
    }

    /// R9.4: a push shown as a companion opens the companion's chat, even for a crew child's completion.
    func testCompanionPushRoutesToTheCompanionNotTheCrewChild() throws {
        let device = Curve25519.KeyAgreement.PrivateKey()
        let plaintext = try JSONSerialization.data(withJSONObject: ["runtime_id": "rt-1", "workspace_id": "ws-1",
            "thread_id": "astra-child", "turn_id": "turn-1", "kind": "completed", "title": "Juniper · Astra review", "snippet": "Done",
            "target": "companion", "companion": ["id": "cmp_juniper", "name": "Juniper", "crew": true,
                                                 "workspace_id": "verde-companions", "thread_id": "th_juniper"]] as [String: Any])
        let envelope = try Sealer.seal(plaintext, to: device.publicKey)
        let content = PushContentBuilder.content(for: placeholder(envelope)) { [(host: "alpha", record: try! Sealer.record(device, runtime: "rt-1"))] }
        let route = try XCTUnwrap(content.userInfo["verde"] as? [String: String])
        XCTAssertEqual(route["companion_id"], "cmp_juniper")
        let open = try XCTUnwrap(PushTarget.parse(content.userInfo, action: UNNotificationDefaultActionIdentifier))
        XCTAssertEqual(open.opensCompanion, "cmp_juniper")
        XCTAssertEqual(open.threadID, "astra-child", "the child stays as secondary info")
        // Approve/Deny/Reply still need the notified chat's screen.
        XCTAssertNil(PushTarget.parse(content.userInfo, action: PushCategory.replyAction, text: "ok")?.opensCompanion)

        // A companion's own turn: same rule.
        let own: [AnyHashable: Any] = ["verde": ["host_id": "alpha", "workspace_id": "verde-companions", "thread_id": "th_juniper",
                                                 "kind": "completed", "companion_id": "cmp_juniper"]]
        XCTAssertEqual(PushTarget.parse(own, action: UNNotificationDefaultActionIdentifier)?.opensCompanion, "cmp_juniper")
        // An ordinary chat keeps its thread target.
        let plain = try Sealer.seal(try Sealer.payload(kind: "completed"), to: device.publicKey)
        let plainContent = PushContentBuilder.content(for: placeholder(plain)) { [(host: "alpha", record: try! Sealer.record(device, runtime: "rt-1"))] }
        let plainTarget = try XCTUnwrap(PushTarget.parse(plainContent.userInfo, action: UNNotificationDefaultActionIdentifier))
        XCTAssertNil(plainTarget.opensCompanion)
        XCTAssertEqual(plainTarget.threadKey, "alpha/ws-1/th-1")
    }

    /// A browser sign-in opens its request; nothing in the payload turns into a button.
    func testASignInPushOffersOnlyOpen() throws {
        let device = Curve25519.KeyAgreement.PrivateKey()
        let runtime = String(repeating: "a1", count: 16), request = String(repeating: "b2", count: 16)
        let plaintext = try JSONSerialization.data(withJSONObject: ["runtime_id": runtime, "kind": "sign_in",
            "title": "Sign in to Verde on Desk?", "snippet": "code 7KQ4", "sign_in_request_id": request, "workspace_id": "w", "thread_id": "t",
            "turn_id": "turn", "approval": ["turn_id": "turn", "call_id": "call", "whole": true] as [String: Any]] as [String: Any])
        let records = [(host: "alpha", record: try Sealer.record(device, runtime: runtime))]
        let content = PushContentBuilder.content(for: placeholder(try Sealer.seal(plaintext, to: device.publicKey))) { records }
        XCTAssertEqual(content.title, "Sign in to Verde on Desk?")
        XCTAssertEqual(content.body, "A browser is asking. Open Verde to review it.")
        XCTAssertEqual(content.categoryIdentifier, PushCategory.open)
        let category = try XCTUnwrap(PushTarget.categories().first { $0.identifier == content.categoryIdentifier })
        XCTAssertFalse(category.actions.contains { ["Approve", "Allow", "Deny"].contains($0.title) })
        let target = try XCTUnwrap(PushTarget.parse(content.userInfo, action: PushCategory.approveAction))
        XCTAssertEqual(target.signInRequestID, request)
        XCTAssertEqual(target.action, .open)
    }

    func testDecryptFailureLeavesThePlaceholderAsIs() throws {
        let device = Curve25519.KeyAgreement.PrivateKey()
        let stranger = Curve25519.KeyAgreement.PrivateKey()
        let envelope = try Sealer.seal(try Sealer.payload(kind: "completed"), to: device.publicKey)
        let wrongKey = [(host: "alpha", record: try Sealer.record(stranger, runtime: "rt-1"))]
        let wrongRuntime = [(host: "alpha", record: try Sealer.record(device, runtime: "rt-other"))]
        for (name, original, records) in [("wrong key", placeholder(envelope), wrongKey),
                                          ("wrong runtime", placeholder(envelope), wrongRuntime),
                                          ("no keys", placeholder(envelope), []),
                                          ("garbage", placeholder("not-an-envelope"), wrongKey),
                                          ("no ciphertext", placeholder(nil), wrongKey)] {
            let content = PushContentBuilder.content(for: original) { records }
            XCTAssertTrue(content === original, name)
            XCTAssertEqual(content.body, "A Verde chat needs attention", name)
            XCTAssertNil(PushTarget.parse(content.userInfo, action: UNNotificationDefaultActionIdentifier), name)
        }
    }

    func testQuickAnswerActionsStayBoundToDecryptedChoice() throws {
        let device = Curve25519.KeyAgreement.PrivateKey()
        let records = [(host: "alpha", record: try Sealer.record(device, runtime: "rt-1"))]
        for choices in [[("yes", "Yes"), ("no", "No")], [("r", "Red"), ("b", "Blue")]] {
            let payload: [String: Any] = ["runtime_id": "rt-1", "workspace_id": "ws", "thread_id": "th",
                "turn_id": "turn", "kind": "input_needed", "title": "Choose", "snippet": "Which one?",
                "question_id": "card", "quick_answers": choices.map { ["id": "pick", "option_id": $0.0, "label": $0.1] }]
            let envelope = try Sealer.seal(JSONSerialization.data(withJSONObject: payload), to: device.publicKey)
            let content = PushContentBuilder.content(for: placeholder(envelope)) { records }
            let category = try XCTUnwrap(PushTarget.categories().first { $0.identifier == content.categoryIdentifier })
            XCTAssertEqual(category.actions.map(\.title), choices[0].0 == "yes" ? ["Yes", "No"] : ["Option 1", "Option 2"])
            if choices[0].0 == "r" { XCTAssertTrue(content.body.contains("1. Red\n2. Blue")) }
            let button = try XCTUnwrap(category.actions.last)
            XCTAssertTrue(button.options.contains([.authenticationRequired, .foreground]))
            let target = try XCTUnwrap(PushTarget.parse(content.userInfo, action: button.identifier))
            guard case .answer(let action) = target.action else { return XCTFail("Expected a structured answer") }
            XCTAssertEqual(target.hostID, "alpha")
            XCTAssertEqual(action.cardID, "card")
            XCTAssertEqual(action.promptID, "pick")
            XCTAssertEqual(action.optionID, choices[1].0)
            XCTAssertEqual(PushTarget.parse(content.userInfo, action: PushCategory.answerActions[2])?.action, .question)
            XCTAssertEqual(PushTarget.parse(content.userInfo, action: PushCategory.replyAction, text: "ignore")?.action, .question)
        }
    }

    /// App lock on: the notification says only that something waits, and still opens the right place.
    func testAppLockHidesEverythingButTheRoute() throws {
        let device = Curve25519.KeyAgreement.PrivateKey()
        let records = [(host: "alpha", record: try Sealer.record(device, runtime: "rt-1"))]
        let question: [String: Any] = ["runtime_id": "rt-1", "workspace_id": "ws-1", "thread_id": "th-1", "turn_id": "turn-1",
            "kind": "input_needed", "title": "Moss secret", "snippet": "Which secret?", "question_id": "card",
            "quick_answers": [["id": "pick", "option_id": "yes", "label": "Yes"], ["id": "pick", "option_id": "no", "label": "No"]],
            "companion": ["id": "cmp_moss", "name": "Moss secret", "crew": false, "workspace_id": "verde-companions", "thread_id": "th_m"]]
        for payload in [try JSONSerialization.data(withJSONObject: question),
                        try Sealer.approval(call: "2", whole: true), try Sealer.payload(kind: "completed")] {
            let envelope = try Sealer.seal(payload, to: device.publicKey)
            let hidden = PushContentBuilder.decrypted(for: placeholder(envelope), hidden: true) { records }
            XCTAssertNil(hidden.model, "No sender picture or name can be built from it")
            XCTAssertEqual(hidden.content.title, "Verde needs you")
            XCTAssertEqual(hidden.content.body, "")
            XCTAssertEqual(hidden.content.subtitle, "")
            XCTAssertEqual(hidden.content.categoryIdentifier, PushCategory.open, "Nothing is answered unseen")
            XCTAssertNil(hidden.content.userInfo["ciphertext"])
            let route = try XCTUnwrap(hidden.content.userInfo["verde"] as? [String: String])
            XCTAssertNil(route["prompt_id"])
            XCTAssertTrue(PushCategory.answerActions.allSatisfy { route[$0] == nil })
            for text in ["secret", "Fix the build", "Run the tests"] {
                XCTAssertFalse(route.values.contains { $0.contains(text) }, text)
            }
            let target = try XCTUnwrap(PushTarget.parse(hidden.content.userInfo, action: UNNotificationDefaultActionIdentifier))
            XCTAssertEqual(target.threadKey, "alpha/ws-1/th-1")
            // The same push with the lock off still says it.
            let shown = PushContentBuilder.decrypted(for: placeholder(envelope), hidden: false) { records }
            XCTAssertNotNil(shown.model)
            XCTAssertNotEqual(shown.content.title, "Verde needs you")
        }
    }

    func testTargetParsingAndForegroundPresentation() {
        let info: [AnyHashable: Any] = ["verde": ["host_id": "alpha", "workspace_id": "ws", "thread_id": "th", "kind": "completed"]]
        XCTAssertEqual(PushTarget.parse(info, action: PushCategory.replyAction, text: "  ship it \n")?.action, .reply("ship it"))
        XCTAssertEqual(PushTarget.parse(info, action: PushCategory.replyAction, text: "   ")?.action, .open)
        XCTAssertEqual(PushTarget.parse(info, action: PushCategory.denyAction)?.action, .open)
        // No thread: actions degrade to opening the host.
        let hostOnly = PushTarget.parse(["verde": ["host_id": "alpha", "workspace_id": "ws", "kind": "test"]], action: PushCategory.approveAction)
        XCTAssertEqual(hostOnly?.action, .open)
        XCTAssertNil(hostOnly?.threadID)
        XCTAssertNil(PushTarget.parse(["verde": ["host_id": "a\u{1}b", "kind": "completed"]], action: ""))
        let target = PushTarget.parse(info, action: UNNotificationDefaultActionIdentifier)
        XCTAssertEqual(presentationOptions(for: target, visible: ["alpha/ws/th"]), [])
        XCTAssertEqual(presentationOptions(for: target, visible: ["alpha/ws/other", "alpha/ws/third"]), [.banner, .list, .sound])
        XCTAssertEqual(presentationOptions(for: target, visible: ["alpha/ws/other", "alpha/ws/th"]), [])
        XCTAssertEqual(presentationOptions(for: nil, visible: []), [.banner, .list, .sound])
        let categories = PushTarget.categories()
        let approval = categories.first { $0.identifier == PushCategory.approval }
        XCTAssertEqual(approval?.actions.map(\.identifier), [PushCategory.approveAction, PushCategory.denyAction])
        XCTAssertTrue(approval?.actions.allSatisfy { $0.options.contains(.authenticationRequired) } == true)
        XCTAssertTrue(categories.first { $0.identifier == PushCategory.reply }?.actions.first is UNTextInputNotificationAction)
    }
}

// MARK: - Shared Keychain

private final class GroupKeychain: KeychainAPI {
    var items: [String: (group: String?, data: Data)] = [:]
    var queries: [[String: Any]] = []
    func copy(_ query: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>) -> OSStatus {
        let q = query as! [String: Any]
        queries.append(q)
        let group = q[kSecAttrAccessGroup as String] as? String
        let visible = items.filter { group == nil || $0.value.group == group }
        if q[kSecMatchLimit as String] as? String == kSecMatchLimitAll as String {
            guard !visible.isEmpty else { return errSecItemNotFound }
            result.pointee = visible.keys.map { [kSecAttrAccount as String: $0] } as CFArray
            return errSecSuccess
        }
        guard let item = visible[q[kSecAttrAccount as String] as! String] else { return errSecItemNotFound }
        result.pointee = item.data as CFData
        return errSecSuccess
    }
    func update(_ query: CFDictionary, _ attributes: CFDictionary) -> OSStatus {
        let q = query as! [String: Any]
        queries.append(q)
        let key = q[kSecAttrAccount as String] as! String
        guard let item = items[key] else { return errSecItemNotFound }
        items[key] = (item.group, (attributes as! [String: Any])[kSecValueData as String] as! Data)
        return errSecSuccess
    }
    func add(_ query: CFDictionary) -> OSStatus {
        let q = query as! [String: Any]
        queries.append(q)
        XCTAssertEqual(q[kSecAttrAccessible as String] as? String, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        items[q[kSecAttrAccount as String] as! String] = (q[kSecAttrAccessGroup as String] as? String, q[kSecValueData as String] as! Data)
        return errSecSuccess
    }
    func remove(_ query: CFDictionary) -> OSStatus {
        let q = query as! [String: Any]
        queries.append(q)
        return items.removeValue(forKey: q[kSecAttrAccount as String] as! String) == nil ? errSecItemNotFound : errSecSuccess
    }
}

final class SharedKeychainTests: XCTestCase {
    let group = "ABCDE12345.dev.verdeai.app.shared"

    func testGroupNeedsATeamPrefix() {
        XCTAssertEqual(SharedKeychain.resolve(group), group)
        XCTAssertNil(SharedKeychain.resolve("dev.verdeai.app.shared"))
        XCTAssertNil(SharedKeychain.resolve(".dev.verdeai.app.shared"))
        XCTAssertNil(SharedKeychain.resolve("$(AppIdentifierPrefix)dev.verdeai.app.shared"))
        XCTAssertNil(SharedKeychain.resolve(nil))
        XCTAssertEqual(SharedKeychain.pushHost("vc/1/alpha/push"), "alpha")
        XCTAssertNil(SharedKeychain.pushHost("vc/1/alpha/credential"))
        XCTAssertNil(SharedKeychain.pushHost("vc/1//push"))
    }

    func testOnlyPushRecordsGoToTheSharedGroupAndTheExtensionReadsThem() throws {
        let api = GroupKeychain()
        let storage = KeychainStorage(api: api, sharedGroup: group)
        try storage.put("vc/1/alpha/push", value: Data("a".utf8))
        try storage.put("vc/1/beta/push", value: Data("b".utf8))
        try storage.put("vc/1/alpha/credential", value: Data("secret".utf8))
        try storage.put("ios/1/push", value: Data("state".utf8))
        XCTAssertEqual(api.items["vc/1/alpha/push"]?.group, group)
        XCTAssertNil(api.items["vc/1/alpha/credential"]?.group)
        XCTAssertNil(api.items["ios/1/push"]?.group)
        XCTAssertEqual(try storage.get("vc/1/alpha/push"), Data("a".utf8))

        let records = SharedKeychain.pushRecords(api: api, group: group)
        XCTAssertEqual(records.map(\.host), ["alpha", "beta"])
        XCTAssertEqual(records.map(\.record), [Data("a".utf8), Data("b".utf8)])
        XCTAssertTrue(api.queries.suffix(3).allSatisfy { $0[kSecAttrAccessGroup as String] as? String == group })

        try storage.delete("vc/1/alpha/push")
        XCTAssertEqual(SharedKeychain.pushRecords(api: api, group: group).map(\.host), ["beta"])
        XCTAssertTrue(SharedKeychain.pushRecords(api: GroupKeychain(), group: group).isEmpty)
    }
}

final class PushPrivacyFlagTests: XCTestCase {
    private let group = "ABCDE12345.dev.verdeai.app.shared"

    func testOnlyAnExplicitOffShowsContent() {
        let api = GroupKeychain()
        XCTAssertTrue(SharedKeychain.hidesContent(api: api, group: group), "Never written")
        for (value, hides) in [("off", false), ("on", true), ("", true), ("OFF", true), ("0", true)] {
            api.items[SharedKeychain.privacyAccount] = (group, Data(value.utf8))
            XCTAssertEqual(SharedKeychain.hidesContent(api: api, group: group), hides, value)
        }
        api.items[SharedKeychain.privacyAccount] = (nil, Data("off".utf8))
        XCTAssertTrue(SharedKeychain.hidesContent(api: api, group: group), "Outside the shared group the extension can't read it")
    }

    func testAnUnreadableKeychainHidesContent() {
        final class Locked: KeychainAPI {
            func copy(_ query: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>) -> OSStatus { errSecInteractionNotAllowed }
            func update(_ query: CFDictionary, _ attributes: CFDictionary) -> OSStatus { errSecInteractionNotAllowed }
            func add(_ query: CFDictionary) -> OSStatus { errSecInteractionNotAllowed }
            func remove(_ query: CFDictionary) -> OSStatus { errSecInteractionNotAllowed }
        }
        XCTAssertTrue(SharedKeychain.hidesContent(api: Locked(), group: group))
    }

    func testTheAppWritesTheFlagWhereTheExtensionReadsIt() throws {
        let api = GroupKeychain()
        let storage = KeychainStorage(api: api, sharedGroup: group)
        try storage.put(SharedKeychain.privacyAccount, value: SharedKeychain.privacyValue(hidden: false))
        XCTAssertEqual(api.items[SharedKeychain.privacyAccount]?.group, group)
        XCTAssertFalse(SharedKeychain.hidesContent(api: api, group: group))
        try storage.put(SharedKeychain.privacyAccount, value: SharedKeychain.privacyValue(hidden: true))
        XCTAssertTrue(SharedKeychain.hidesContent(api: api, group: group))
        // The lock's own settings stay the app's.
        try storage.put(AppLock.key, value: Data("{}".utf8))
        XCTAssertNil(api.items[AppLock.key]?.group)
        XCTAssertTrue(SharedKeychain.pushRecords(api: api, group: group).isEmpty, "The flag is no key record")
    }
}

// MARK: - Relay

private final class RelayStub: URLProtocol {
    struct Call: Equatable {
        var method: String
        var url: String
        var body: [String: String]
    }
    private static let lock = NSLock()
    private static var log: [Call] = []
    private static var handler: (Call) -> (Int, [String: Any]?) = { _ in (500, nil) }
    static var calls: [Call] { lock.lock(); defer { lock.unlock() }; return log }
    static func reset(_ respond: @escaping (Call) -> (Int, [String: Any]?)) {
        lock.lock(); log = []; handler = respond; lock.unlock()
    }
    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RelayStub.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read <= 0 { break }
                data.append(buffer, count: read)
            }
            stream.close()
        }
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        let call = Call(method: request.httpMethod ?? "", url: request.url?.absoluteString ?? "",
                        body: (try? JSONSerialization.jsonObject(with: data) as? [String: String]) ?? [:])
        Self.lock.lock()
        Self.log.append(call)
        let respond = Self.handler
        Self.lock.unlock()
        let (status, body) = respond(call)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"])!,
            cacheStoragePolicy: .notAllowed)
        if let body { client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: body)) }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private let token = Data((0..<32).map { UInt8($0) })
private let tokenHex = "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"

final class PushRelayTests: XCTestCase {
    func testRegisterAndDeleteFollowTheRelayContract() async throws {
        RelayStub.reset { call in call.method == "POST" ? (201, ["send_token": "v1.abc.def"]) : (204, nil) }
        let relay = PushRelayClient(base: URL(string: "https://relay.test/base")!, session: RelayStub.session())
        let send = try await relay.register(token: tokenHex, environment: "sandbox")
        XCTAssertEqual(send, "v1.abc.def")
        try await relay.unregister(sendToken: send)
        XCTAssertEqual(RelayStub.calls, [
            .init(method: "POST", url: "https://relay.test/base/v1/register",
                  body: ["platform": "ios", "push_token": tokenHex, "environment": "sandbox"]),
            .init(method: "DELETE", url: "https://relay.test/base/v1/register", body: ["send_token": "v1.abc.def"]),
        ])
    }

    func testRelayErrors() async throws {
        let relay = PushRelayClient(base: URL(string: "https://relay.test")!, session: RelayStub.session())
        RelayStub.reset { _ in (410, ["error": "gone"]) }
        try await relay.unregister(sendToken: "v1.x.y") // Already revoked: success.
        for (status, body) in [(503, nil), (429, nil), (302, nil), (201, ["send_token": ""]), (201, ["other": "x"])] as [(Int, [String: Any]?)] {
            RelayStub.reset { _ in (status, body) }
            do {
                _ = try await relay.register(token: tokenHex, environment: "production")
                XCTFail("status \(status) should fail")
            } catch let error as PushRelayError {
                XCTAssertEqual(error, status == 201 ? .invalidResponse : .status(status))
            }
            XCTAssertEqual(RelayStub.calls.count, 1, "redirects are not followed")
        }
    }
}

// MARK: - Registration

@MainActor
private final class FakeSystem: PushSystem {
    var status: PushAuthorization = .authorized
    var grant = true
    var requests = 0
    var remoteRegistrations = 0
    func authorization() async -> PushAuthorization { status }
    func requestAuthorization() async -> Bool {
        requests += 1
        if grant { status = .authorized }
        return grant
    }
    func registerForRemoteNotifications() { remoteRegistrations += 1 }
}

@MainActor
private final class FakeHosts: PushHosts {
    var pushCatalogLoaded = true
    var pushHostIDs: [String] = []
    var views: [String: HostView] = [:]
    var accept = true
    var registrations: [(host: String, send: String, seed: String)] = []
    func pushView(_ id: String) -> HostView? { views[id] }
    func pushRegister(_ id: String, sendToken: String, keySeed: String) async -> Bool {
        registrations.append((id, sendToken, keySeed))
        return accept
    }
    func add(_ id: String, auth: String = "paired", ready: Bool = true) {
        if !pushHostIDs.contains(id) { pushHostIDs.append(id) }
        var view = hostView(id, id, phase: ready ? "ready" : "connecting", lifecycle: .foreground, auth: auth, sync: "ready")
        view.capabilities = ["device.push.v1"]
        view.scopes = ["device:write", "chat:write"]
        views[id] = view
    }
}

@MainActor
final class PushRegistryTests: XCTestCase {
    private func registry(relay: String? = "https://relay.test", storage: MemoryStorage = MemoryStorage(),
                          system: FakeSystem, hosts: FakeHosts) -> PushRegistry {
        // The stub runs on URLSession's queue; the counter is only touched there.
        var sends = 0
        RelayStub.reset { call in
            guard call.method == "POST" else { return (204, nil) }
            sends += 1
            return (201, ["send_token": "v1.send\(sends).mac"])
        }
        let registry = PushRegistry(config: PushConfig(relayURL: relay.flatMap { URL(string: $0) }, environment: "sandbox"),
                                    storage: storage, system: system, session: RelayStub.session(), keySeed: { "c2VlZA==" })
        registry.hosts = hosts
        return registry
    }

    private func state(_ storage: MemoryStorage) throws -> PushState {
        try JSONDecoder().decode(PushState.self, from: XCTUnwrap(storage.values[PushRegistry.stateKey]))
    }

    func testRegistersEachReadyHostWithItsOwnCapability() async throws {
        let storage = MemoryStorage(), system = FakeSystem(), hosts = FakeHosts()
        hosts.add("alpha")
        hosts.add("beta", ready: false)
        let registry = registry(storage: storage, system: system, hosts: hosts)
        await registry.refresh()
        XCTAssertEqual(system.remoteRegistrations, 1)
        registry.deviceToken(token)
        await registry.settle()
        XCTAssertEqual(RelayStub.calls.map(\.method), ["POST"])
        XCTAssertEqual(RelayStub.calls.first?.body["push_token"], tokenHex)
        XCTAssertEqual(hosts.registrations.map(\.host), ["alpha"])
        XCTAssertEqual(hosts.registrations.first?.send, "v1.send1.mac")

        hosts.add("beta")
        registry.hostChanged("beta")
        await registry.settle()
        XCTAssertEqual(hosts.registrations.map(\.send), ["v1.send1.mac", "v1.send2.mac"])
        let saved = try state(storage)
        XCTAssertEqual(saved.hosts["alpha"]?.send_token, "v1.send1.mac")
        XCTAssertEqual(saved.hosts["beta"]?.send_token, "v1.send2.mac")
        XCTAssertEqual(saved.hosts["alpha"]?.token_digest, PushRegistry.digest(token: tokenHex, environment: "sandbox"))

        // Same token on the next launch: no new capability, the host is registered again (idempotent).
        let again = self.registry(storage: storage, system: system, hosts: hosts)
        await again.refresh()
        again.deviceToken(token)
        await again.settle()
        XCTAssertEqual(RelayStub.calls, [])
        XCTAssertEqual(hosts.registrations.count, 4)
    }

    func testTokenRotationRegistersNewThenDeletesOld() async throws {
        let storage = MemoryStorage(), system = FakeSystem(), hosts = FakeHosts()
        hosts.add("alpha")
        let registry = registry(storage: storage, system: system, hosts: hosts)
        await registry.refresh()
        registry.deviceToken(token)
        await registry.settle()

        hosts.accept = false
        registry.deviceToken(Data(repeating: 7, count: 32))
        await registry.settle()
        // The host hasn't confirmed the new capability: the old one is kept.
        XCTAssertEqual(RelayStub.calls.map(\.method), ["POST", "POST"])
        XCTAssertEqual(try state(storage).hosts["alpha"]?.previous, "v1.send1.mac")

        hosts.accept = true
        await registry.refresh() // Next foreground retries.
        await registry.settle()
        XCTAssertEqual(hosts.registrations.map(\.send), ["v1.send1.mac", "v1.send2.mac", "v1.send2.mac"])
        XCTAssertEqual(RelayStub.calls.last, .init(method: "DELETE", url: "https://relay.test/v1/register", body: ["send_token": "v1.send1.mac"]))
        let saved = try state(storage)
        XCTAssertEqual(saved.hosts["alpha"]?.send_token, "v1.send2.mac")
        XCTAssertNil(saved.hosts["alpha"]?.previous)
        XCTAssertEqual(saved.retired, [])
    }

    func testSignOutAndRemovalDeleteTheHostCapability() async throws {
        let storage = MemoryStorage(), system = FakeSystem(), hosts = FakeHosts()
        hosts.add("alpha")
        hosts.add("beta")
        let registry = registry(storage: storage, system: system, hosts: hosts)
        await registry.refresh()
        registry.deviceToken(token)
        await registry.settle()

        RelayStub.reset { _ in (503, nil) }
        hosts.add("alpha", auth: "signed_out")
        registry.hostChanged("alpha")
        await registry.settle()
        XCTAssertNil(try state(storage).hosts["alpha"])
        XCTAssertEqual(try state(storage).retired, ["v1.send1.mac"], "kept for retry while the relay is down")

        RelayStub.reset { _ in (204, nil) }
        hosts.pushHostIDs = []
        hosts.views = [:]
        registry.hostChanged("beta")
        await registry.settle()
        XCTAssertEqual(Set(RelayStub.calls.map { $0.body["send_token"] }), ["v1.send1.mac", "v1.send2.mac"])
        XCTAssertTrue(RelayStub.calls.allSatisfy { $0.method == "DELETE" })
        XCTAssertEqual(try state(storage), PushState())
    }

    func testNothingIsRetiredBeforeTheCatalogLoads() async throws {
        let storage = MemoryStorage(), system = FakeSystem(), hosts = FakeHosts()
        hosts.add("alpha")
        let registry = registry(storage: storage, system: system, hosts: hosts)
        await registry.refresh()
        registry.deviceToken(token)
        await registry.settle()
        hosts.pushCatalogLoaded = false
        hosts.pushHostIDs = []
        registry.hostChanged("alpha")
        await registry.settle()
        XCTAssertEqual(try state(storage).hosts["alpha"]?.send_token, "v1.send1.mac")
    }

    func testDeniedPermissionRetiresCapabilities() async throws {
        let storage = MemoryStorage(), system = FakeSystem(), hosts = FakeHosts()
        hosts.add("alpha")
        let registry = registry(storage: storage, system: system, hosts: hosts)
        await registry.refresh()
        registry.deviceToken(token)
        await registry.settle()
        system.status = .denied
        await registry.refresh()
        await registry.settle()
        XCTAssertEqual(RelayStub.calls.last?.method, "DELETE")
        XCTAssertEqual(try state(storage), PushState())
    }

    func testPushOpenReturnsGenericNoticeOrRejectsMalformedRequests() throws {
        let generic = try PushDecrypt.open(PushOpenInput(envelope: "not-an-envelope",
            keys: [.init(host_id: "alpha", record_base64: "e30=")], recent: []))
        XCTAssertFalse(generic.opened)
        XCTAssertNotNil(generic.error)
        XCTAssertNil(generic.host_id)
        XCTAssertTrue(generic.deep_link.hasPrefix("verde://open"))
        XCTAssertFalse(generic.title.isEmpty)
        XCTAssertThrowsError(try PushDecrypt.open(PushOpenInput(api_version: 2, envelope: "x", keys: [])))
    }
}

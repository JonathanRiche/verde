import SwiftUI
import UIKit
import XCTest
@testable import VerdeApp

/// Typing in the real root view: what a keystroke costs the main thread, and which views it draws
/// again. The times are only printed (`TYPING …` lines), since a simulator says nothing about how
/// fast a phone is; they are for comparing two builds on one machine. The counts are what the tests
/// hold on to: they are the same on every machine.
@MainActor
final class TypingLatencyTests: XCTestCase {
    private enum Surface: String { case chat, companion }

    private final class OneCompanionRPC: CompanionRPC {
        func call(_ method: CompanionMethod, params: Data) async throws -> Data {
            switch method {
            case .list:
                return Data("""
                {"revision":3,"active_id":"juniper","companions":[{"id":"juniper","name":"Juniper","look":"moss",
                 "workspace_id":"\(chatWS)","thread_id":"\(chatThread)","sort_index":1}]}
                """.utf8)
            case .linksList: return Data(#"{"links":[]}"#.utf8)
            default: throw CompanionRPCError.remote(code: "unscripted")
            }
        }
    }

    private final class NoCompanionRPC: CompanionRPC {
        func call(_ method: CompanionMethod, params: Data) async throws -> Data {
            guard method == .list else { throw CompanionRPCError.remote(code: "unscripted") }
            return Data(#"{"revision":3,"companions":[]}"#.utf8)
        }
    }

    @MainActor private final class QuietPush: PushSystem {
        func authorization() async -> PushAuthorization { .denied }
        func requestAuthorization() async -> Bool { false }
        func registerForRemoteNotifications() {}
    }

    /// The main thread's working time between two moments, from its run loop's sleeps and wakes.
    private final class MainThreadMeter {
        struct Sample {
            /// From the keystroke until the run loop first had nothing left to do: the text and
            /// everything drawn with it is committed by then.
            var commit = 0.0
            /// All work until the next keystroke, in milliseconds, and its longest stretch.
            var busy = 0.0
            var longest = 0.0
        }
        private var observers: [CFRunLoopObserver] = []
        private var woke = CACurrentMediaTime()
        private var started = CACurrentMediaTime()
        private var sample = Sample()

        init() {
            add(.afterWaiting, order: CFIndex.min) { [unowned self] in self.woke = CACurrentMediaTime() }
            // After Core Animation's own commit (order 2,000,000).
            add(.beforeWaiting, order: CFIndex.max) { [unowned self] in self.slept() }
        }
        private func add(_ activity: CFRunLoopActivity, order: CFIndex, _ body: @escaping () -> Void) {
            guard let observer = CFRunLoopObserverCreateWithHandler(nil, activity.rawValue, true, order, { _, _ in body() }) else { return }
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
            observers.append(observer)
        }
        private func slept() {
            let now = CACurrentMediaTime()
            if sample.commit == 0 { sample.commit = (now - started) * 1000 }
            count(until: now)
        }
        private func count(until now: Double) {
            let stretch = max(0, now - max(woke, started)) * 1000
            sample.busy += stretch
            sample.longest = max(sample.longest, stretch)
        }
        func begin() { started = CACurrentMediaTime(); woke = started; sample = Sample() }
        func end() -> Sample { count(until: CACurrentMediaTime()); return sample }
        func invalidate() { observers.forEach { CFRunLoopRemoveObserver(CFRunLoopGetMain(), $0, .commonModes) } }
    }

    private struct Step {
        var name: String
        var samples: [MainThreadMeter.Sample] = []
        var views: [String: Int] = [:]
        func perKey(_ view: String) -> Double { Double(views[view] ?? 0) / Double(max(1, samples.count)) }

        var line: String {
            func column(_ value: (MainThreadMeter.Sample) -> Double) -> String {
                let sorted = samples.map(value).sorted()
                guard let last = sorted.last else { return "-" }
                return String(format: "%.1f/%.1f/%.1f", sorted[sorted.count / 2], sorted[min(sorted.count - 1, sorted.count * 95 / 100)], last)
            }
            let drawn = views.sorted { $0.key < $1.key }
                .map { String(format: "%@ %.1f", $0.key, Double($0.value) / Double(max(1, samples.count))) }.joined(separator: ", ")
            return "\(name) n=\(samples.count) commit \(column(\.commit)) busy \(column(\.busy)) longest \(column(\.longest)) | per key: \(drawn)"
        }
    }

    private var window: UIWindow?
    private var harness: ChatHarness?
    private var meter: MainThreadMeter?
    private var keyboard: CGFloat = 0
    private var keyboardObserver: NSObjectProtocol?

    override func setUp() async throws {
        try await super.setUp()
        executionTimeAllowance = 120
        keyboardObserver = NotificationCenter.default.addObserver(forName: UIResponder.keyboardDidShowNotification, object: nil, queue: .main) { [weak self] note in
            let height = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect)?.height ?? 0
            MainActor.assumeIsolated { self?.keyboard = height }
        }
    }

    override func tearDown() async throws {
        if let keyboardObserver { NotificationCenter.default.removeObserver(keyboardObserver) }
        try await close()
        try await super.tearDown()
    }

    private func close() async throws {
        meter?.invalidate()
        meter = nil
        window?.endEditing(true)
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
        await harness?.close()
        harness = nil
        CompanionModel.makeRPC = CompanionModel.liveRPC
        _ = PushInbox.shared.take()
    }

    func testShortChat() async throws { try await measure(.chat, rows: 4) }
    func testLongChat() async throws { try await measure(.chat, rows: 140) }
    func testVeryLongChat() async throws { try await measure(.chat, rows: 400) }
    func testShortCompanion() async throws { try await measure(.companion, rows: 4) }
    func testLongCompanion() async throws { try await measure(.companion, rows: 140) }

    private func rows(_ count: Int) -> [ChatRow] {
        let sentence = "The quick brown fox checks the build, reads the log and reports what it found before it moves on. "
        return (0..<count).map { index in
            var row = ChatRow(id: "typing-\(index)", role: index % 2 == 0 ? "user" : "assistant", author: index % 2 == 0 ? "You" : "Codex",
                              body: String(repeating: sentence, count: index % 2 == 0 ? 1 : 6) + "Row \(index).")
            row.message_id = "m-typing-\(index)"
            return row
        }
    }

    private func open(_ surface: Surface, rows count: Int) async throws -> UITextView {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            throw XCTSkip("No window scene in the test host.")
        }
        let rpc: CompanionRPC = surface == .companion ? OneCompanionRPC() as CompanionRPC : NoCompanionRPC()
        CompanionModel.makeRPC = { _, _ in rpc }
        let harness = ChatHarness()
        self.harness = harness
        let history = rows(count)
        try await harness.launch { core in
            core.canReply = true
            core.extraRows = history
            core.announcesChangesOnly = true
        }
        let companion = CompanionModel(browse: harness.browse)
        let voice = CompanionVoice()
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        window.rootViewController = UIHostingController(rootView: RootView(
            hosts: harness.hosts, browse: harness.browse,
            push: PushRegistry(config: PushConfig(relayURL: nil, environment: "sandbox"), storage: MemoryStorage(), system: QuietPush()),
            companion: companion, companionVoice: voice, live: LiveVoice(companion: companion, speech: voice),
            lock: AppLock(storage: MemoryStorage())))
        window.makeKeyAndVisible()
        self.window = window
        if surface == .companion { try await waitUntil("companion roster", timeout: 30) { companion.active != nil } }
        try await Task.sleep(for: .seconds(1))
        let identifier = surface == .companion ? "companion-composer-field" : "composer-field"
        // SwiftUI can drop a push made while the root view still settles; ask again.
        for _ in 0..<3 where composerField(identifier) == nil {
            PushInbox.shared.open(PushTarget(hostID: "alpha", workspaceID: chatWS, threadID: chatThread, turnID: nil, kind: "turn_completed",
                                             action: .open, companionID: surface == .companion ? "juniper" : nil))
            for _ in 0..<50 where composerField(identifier) == nil { try await Task.sleep(for: .milliseconds(100)) }
        }
        let field = try XCTUnwrap(composerField(identifier), "composer on screen")
        XCTAssertTrue(field.becomeFirstResponder())
        try await waitUntil("composer ready", timeout: 10) { field.isEditable && harness.core.ensured }
        // The push, the keyboard and the rows' markdown.
        try await Task.sleep(for: .seconds(3))
        return field
    }

    private func composerField(_ identifier: String) -> UITextView? {
        func find(_ view: UIView) -> UITextView? {
            if let text = view as? UITextView, text.isEditable, text.accessibilityIdentifier == identifier || text.accessibilityLabel == "Message" { return text }
            for child in view.subviews { if let found = find(child) { return found } }
            return nil
        }
        return window.flatMap(find)
    }

    /// One keystroke at a time, `pace` apart (80 ms is quick thumbs).
    private func step(_ name: String, count: Int, pace: Duration = .milliseconds(80), _ key: (Int) -> Void) async throws -> Step {
        let meter = self.meter ?? MainThreadMeter()
        self.meter = meter
        var step = Step(name: name)
        RenderProbe.start()
        for index in 0..<count {
            meter.begin()
            key(index)
            try await Task.sleep(for: pace)
            step.samples.append(meter.end())
        }
        step.views = RenderProbe.stop()
        return step
    }

    private func expectRowsLeftAlone(_ step: Step, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(step.views["MessageRow"] ?? 0, 0, "message rows drawn while \(step.name)", file: file, line: line)
        XCTAssertEqual(step.views["TranscriptRow"] ?? 0, 0, "rows drawn while \(step.name)", file: file, line: line)
    }

    /// The caret, composed text (an IME, dictation) and a send, through the real field and the saves
    /// that happen meanwhile.
    func testTheFieldKeepsCaretAndMarkedTextThroughSaves() async throws {
        for surface in [Surface.chat, .companion] {
            let field = try await open(surface, rows: 4)
            let core = try XCTUnwrap(harness?.core)
            func drafts() -> [String] { core.events.all.compactMap { if case .draft_set(let value) = $0 { return value.text }; return nil } }
            for letter in "hello world" { field.insertText(String(letter)) }
            field.selectedRange = NSRange(location: 5, length: 0)
            field.insertText("X")
            XCTAssertEqual(field.selectedRange, NSRange(location: 6, length: 0))
            try await waitUntil("saved") { drafts().last == "helloX world" }
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(field.text, "helloX world")
            XCTAssertEqual(field.selectedRange, NSRange(location: 6, length: 0), "a save leaves the caret alone")

            // A selected word replaced, as autocorrect and paste do.
            field.selectedRange = NSRange(location: 0, length: 6)
            field.insertText("Hello")
            XCTAssertEqual(field.text, "Hello world")
            XCTAssertEqual(field.selectedRange, NSRange(location: 5, length: 0))

            field.selectedRange = NSRange(location: 11, length: 0)
            field.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0))
            field.setMarkedText("にほ", selectedRange: NSRange(location: 2, length: 0))
            try await waitUntil("saved while composing") { drafts().last == "Hello worldにほ" }
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertNotNil(field.markedTextRange, "a save must not end composition")
            field.setMarkedText("日本", selectedRange: NSRange(location: 2, length: 0))
            field.unmarkText()
            XCTAssertEqual(field.text, "Hello world日本")
            XCTAssertEqual(field.selectedRange, NSRange(location: 13, length: 0))

            // A send started right after the last key carries it, and clears the field.
            let conversation = try XCTUnwrap(harness)
            let before = drafts().count
            let sender = TranscriptModel(browse: conversation.browse, workspaceID: chatWS, threadID: chatThread)
            sender.start()
            try await waitUntil("saved after composing") { drafts().count > before && drafts().last == "Hello world日本" }
            // Another screen on the same chat (a restored one) shows the saved draft, ready to send.
            try await waitUntil("restored") { sender.input.text == "Hello world日本" && sender.input.canSubmit }
            sender.input.submit()
            try await waitUntil("sent") { core.events.count { if case .send = $0 { return true }; return false } == 1 }
            try await waitUntil("cleared") { field.text.isEmpty }
            sender.stop()
            try await close()
        }
    }

    /// A send makes the field read-only, which takes the keyboard down. UIKit draws the screen again for
    /// that, so it must not happen inside the SwiftUI update that brought the change: now and then the
    /// app never came out of it.
    func testASendTakesTheKeyboardDownAfterTheUpdateNotDuringIt() async throws {
        final class Stacks: @unchecked Sendable { var all: [[String]] = [] }
        for surface in [Surface.chat, .companion] {
            let field = try await open(surface, rows: 4)
            let conversation = try XCTUnwrap(harness)
            field.insertText("hello")
            let sender = TranscriptModel(browse: conversation.browse, workspaceID: chatWS, threadID: chatThread)
            sender.start()
            try await waitUntil("saved, ready to send") { sender.input.text == "hello" && sender.input.canSubmit }
            XCTAssertTrue(field.isFirstResponder)
            // Posted on the main thread while the field gives up the keyboard.
            let ended = Stacks()
            let observer = NotificationCenter.default.addObserver(forName: UITextView.textDidEndEditingNotification, object: field, queue: nil) { _ in
                ended.all.append(Thread.callStackSymbols)
            }
            defer { NotificationCenter.default.removeObserver(observer) }
            sender.input.submit()
            try await waitUntil("read-only while sending") { !field.isEditable && !ended.all.isEmpty }
            // The work put off until later is a closure of `updateUIView` ("U_", "U0_"… in its symbol), so its own
            // frame carries the name too; a frame of the function itself is the update still running.
            let named = ended.all.joined().filter { $0.contains("updateUIView") }
            XCTAssertFalse(named.isEmpty, "the stacks name the app's functions, or the next check proves nothing")
            XCTAssertEqual(named.filter { $0.range(of: "U[0-9]*_", options: .regularExpression) == nil }, [], "the keyboard went down inside a SwiftUI update")
            conversation.deliver { $0.completeSend() }
            try await waitUntil("editable after the send") { field.isEditable && field.text.isEmpty }
            sender.stop()
            try await close()
        }
    }

    /// iOS stores settings of its own at any time, and each time every stored value of the app counts as
    /// written again. That must not draw the conversation; it used to draw every screen.
    func testStoredSettingsWrittenAgainUnchangedLeaveTheScreensAlone() async throws {
        let defaults = UserDefaults.standard
        let collapsed = defaults.bool(forKey: "layout.sidebar.collapsed")
        defer { defaults.set(collapsed, forKey: "layout.sidebar.collapsed") }
        _ = try await open(.chat, rows: 140)
        let keys = ["chatList.device", "chatList.workspaceHost", "chatList.workspaceID"]
        let again = try await step("settings stored again", count: 3, pace: .milliseconds(500)) { _ in
            for key in keys { defaults.set(defaults.string(forKey: key) ?? "", forKey: key) }
            defaults.set(defaults.data(forKey: CompanionShortcuts.key) ?? Data(), forKey: CompanionShortcuts.key)
            defaults.set(collapsed, forKey: "layout.sidebar.collapsed")
        }
        XCTAssertEqual(again.views["RootView"] ?? 0, 0, "the shell")
        expectRowsLeftAlone(again)
        let changed = try await step("list column", count: 1, pace: .milliseconds(1000)) { _ in
            defaults.set(!collapsed, forKey: "layout.sidebar.collapsed")
        }
        XCTAssertGreaterThan(changed.views["RootView"] ?? 0, 0, "a different choice does draw it")
    }

    private func measure(_ surface: Surface, rows count: Int) async throws {
        let field = try await open(surface, rows: count)
        let core = try XCTUnwrap(harness?.core), host = try XCTUnwrap(harness?.hosts.session("alpha")?.host)
        let idiom = UIDevice.current.userInterfaceIdiom == .pad ? "pad" : "phone"
        let label = "TYPING \(idiom) \(Int(window?.bounds.width ?? 0))x\(Int(window?.bounds.height ?? 0)) keyboard \(Int(keyboard)) \(surface.rawValue) \(count) rows:"
        print("\(label) field \(field.bounds.size), \(field.accessibilityIdentifier ?? "")")
        let letters = Array("the quick brown fox checks what the build said ")
        func type(_ index: Int) { field.insertText(String(letters[index % letters.count])) }

        // The first keys warm caches and grow the field.
        _ = try await step("warm", count: 5, type)
        let typing = try await step("typing", count: 40, type)
        print(label, typing.line)
        // The field draws; the chips, menus and buttons around it only when a line is added, the
        // transcript never. Every row used to be drawn again after each pause, when the draft is saved.
        XCTAssertLessThanOrEqual(typing.perKey("ChatComposer"), 0.25, "the composer around the field")
        expectRowsLeftAlone(typing)
        let typed = field.text ?? ""
        let saving = try await step("pause+save", count: 1, pace: .milliseconds(1500), type)
        print(label, saving.line)
        XCTAssertLessThanOrEqual(saving.perKey("ChatComposer"), 4, "draft save")
        // An iPad draws a row or two again here (of 140, where it used to draw them all twice).
        XCTAssertLessThanOrEqual(saving.perKey("MessageRow"), 3, "message rows drawn by a draft save")
        print(label, try await step("resting", count: 1, pace: .milliseconds(1000)) { _ in }.line)
        let deletion = try await step("deletion", count: 20) { _ in field.deleteBackward() }
        print(label, deletion.line)
        XCTAssertLessThanOrEqual(deletion.perKey("ChatComposer"), 0.5, "the composer around the field")
        expectRowsLeftAlone(deletion)
        XCTAssertEqual(field.text, String((typed + String(letters[0])).dropLast(20)), "no key lost or doubled")
        print(label, try await step("newlines", count: 6) { _ in field.insertText("\n") }.line)
        let pasted = String(repeating: "Pasted words that wrap over a few lines on a phone. ", count: 80)
        print(label, try await step("paste", count: 1, pace: .milliseconds(1500)) { _ in field.insertText(pasted) }.line)
        let long = try await step("typing in a long draft", count: 25, type)
        print(label, long.line)
        XCTAssertLessThanOrEqual(long.perKey("ChatComposer"), 0.25, "the composer around the field")
        expectRowsLeftAlone(long)

        // A reply streaming in, about ten updates a second, as the core announces them.
        let history = core.extraRows
        core.turnStatus = "running"
        let stream = Task { @MainActor in
            var body = ""
            while !Task.isCancelled {
                body += "More of the reply arrives here. "
                var row = ChatRow(id: "typing-stream", role: "assistant", author: "Codex", body: body)
                row.delivery = "streaming"
                core.extraRows = history + [row]
                try? await host.send(.timer_fired(EventTimerFired(now_ms: 0, wall_time_ms: 0, timer_id: "stream", generation: "1")))
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        try await Task.sleep(for: .milliseconds(500))
        print(label, try await step("streaming alone", count: 15) { _ in }.line)
        let busy = try await step("typing while streaming", count: 40, type)
        print(label, busy.line)
        // About one update a keystroke, each changing the one row that grows.
        XCTAssertLessThanOrEqual(busy.perKey("MessageRow"), 8, "the streaming row and few others")
        XCTAssertGreaterThan(busy.views["MessageRow"] ?? 0, 0, "the streaming row does grow")
        stream.cancel()
        await stream.value
    }
}

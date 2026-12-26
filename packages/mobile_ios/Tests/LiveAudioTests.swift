import AVFoundation
import SwiftUI
import UIKit
import XCTest
@testable import VerdeApp

final class LiveAudioHoldsTests: XCTestCase {
    func testOldTeardownKeepsTheSessionForTheNextCall() {
        var holds = LiveAudioHolds()
        holds.request(1)
        XCTAssertTrue(holds.acquire(1))
        holds.activated(1, ok: true)
        XCTAssertTrue(holds.mayRun(1))
        holds.end(1)
        XCTAssertFalse(holds.mayRun(1), "an ended call never starts its engine")
        holds.request(2) // Start again before the old release has run.
        XCTAssertFalse(holds.release(1), "the queued call keeps the session")
        XCTAssertTrue(holds.active)
        XCTAssertTrue(holds.acquire(2))
        holds.activated(2, ok: true)
        XCTAssertTrue(holds.mayRun(2))
        holds.end(2)
        XCTAssertTrue(holds.release(2))
        XCTAssertEqual(holds, LiveAudioHolds())
    }

    func testCallEndedBeforeItsAcquireRunsIsSkipped() {
        var holds = LiveAudioHolds()
        holds.request(1)
        holds.end(1)
        XCTAssertFalse(holds.acquire(1))
        XCTAssertFalse(holds.mayRun(1))
        XCTAssertFalse(holds.release(1), "never activated, nothing to deactivate")
        XCTAssertEqual(holds, LiveAudioHolds())
    }

    func testEndedQueuedCallDoesNotKeepTheSession() {
        var holds = LiveAudioHolds()
        holds.request(1)
        XCTAssertTrue(holds.acquire(1))
        holds.activated(1, ok: true)
        holds.request(2)
        holds.end(2)
        holds.end(1)
        XCTAssertTrue(holds.release(1))
        XCTAssertFalse(holds.acquire(2))
        XCTAssertFalse(holds.release(2))
        XCTAssertEqual(holds, LiveAudioHolds())
    }

    func testReleaseWhileAnotherCallHoldsKeepsTheSession() {
        var holds = LiveAudioHolds()
        holds.request(1)
        holds.request(2)
        XCTAssertTrue(holds.acquire(1))
        holds.activated(1, ok: true)
        XCTAssertTrue(holds.acquire(2))
        holds.activated(2, ok: true)
        holds.end(1)
        XCTAssertFalse(holds.release(1))
        XCTAssertTrue(holds.mayRun(2))
        holds.end(2)
        XCTAssertTrue(holds.release(2))
    }

    func testFailedActivationNeverRuns() {
        var holds = LiveAudioHolds()
        holds.request(1)
        XCTAssertTrue(holds.acquire(1))
        holds.activated(1, ok: false)
        XCTAssertFalse(holds.mayRun(1))
        holds.end(1)
        XCTAssertFalse(holds.release(1))
        XCTAssertEqual(holds, LiveAudioHolds())
    }
}

final class LiveAudioSessionTests: XCTestCase {
    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ item: String) { lock.lock(); items.append(item); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return items }
    }

    private final class FakeEngine: LiveAudioEngine, @unchecked Sendable {
        let name: String
        let log: Log
        var fails = false
        var logDeinit = false
        /// Signalled when start begins; start waits for `proceed` when set.
        var started: DispatchSemaphore?
        var proceed: DispatchSemaphore?
        init(_ name: String, _ log: Log) { self.name = name; self.log = log }
        func start(inputRate: Double) throws {
            started?.signal()
            proceed?.wait()
            log.add("start \(name)")
            if fails { throw LiveVoiceError.failed("audio") }
        }
        func stop() { log.add("stop \(name)") }
        deinit { if logDeinit { log.add("deinit \(name)") } }
    }

    private func makeSession(_ log: Log, queue: DispatchQueue, activationFails: Bool = false) -> LiveAudioSession {
        LiveAudioSession(backend: .init(activate: {
            log.add("activate")
            if activationFails { throw LiveVoiceError.failed("audio") }
        }, deactivate: { log.add("deactivate") }), queue: queue)
    }

    func testRapidEndStartEndSkipsAllAudioWork() {
        let log = Log()
        let queue = DispatchQueue(label: "live-audio-test")
        let session = makeSession(log, queue: queue)
        let done = expectation(description: "both calls released")
        queue.suspend()
        let first = session.begin()
        session.run(FakeEngine("a", log), token: first, inputRate: 24000) { ok in log.add("ran a \(ok)") }
        session.finish(first)
        let second = session.begin()
        session.run(FakeEngine("b", log), token: second, inputRate: 24000) { ok in log.add("ran b \(ok)") }
        session.finish(second) { done.fulfill() }
        queue.resume()
        wait(for: [done], timeout: 5)
        XCTAssertEqual(log.all, ["ran a false", "ran b false"])
    }

    func testOldTeardownNeverStopsOrDeactivatesTheNewerCall() {
        let log = Log()
        let queue = DispatchQueue(label: "live-audio-test")
        let session = makeSession(log, queue: queue)
        let first = session.begin()
        let ranFirst = expectation(description: "first call started")
        session.run(FakeEngine("a", log), token: first, inputRate: 24000) { ok in log.add("ran a \(ok)"); ranFirst.fulfill() }
        wait(for: [ranFirst], timeout: 5)

        let ranSecond = expectation(description: "second call started")
        queue.suspend()
        session.finish(first)
        let second = session.begin()
        session.run(FakeEngine("b", log), token: second, inputRate: 16000) { ok in log.add("ran b \(ok)"); ranSecond.fulfill() }
        queue.resume()
        wait(for: [ranSecond], timeout: 5)
        XCTAssertEqual(log.all, ["activate", "start a", "ran a true", "stop a", "activate", "start b", "ran b true"])

        let released = expectation(description: "second call released")
        session.finish(second) { released.fulfill() }
        wait(for: [released], timeout: 5)
        XCTAssertEqual(Array(log.all.suffix(2)), ["stop b", "deactivate"])
    }

    func testEndingDuringEngineStartStopsItAndDeactivates() {
        let log = Log()
        let queue = DispatchQueue(label: "live-audio-test")
        let session = makeSession(log, queue: queue)
        let engine = FakeEngine("a", log)
        engine.started = DispatchSemaphore(value: 0)
        engine.proceed = DispatchSemaphore(value: 0)
        let token = session.begin()
        session.run(engine, token: token, inputRate: 24000) { ok in log.add("ran a \(ok)") }
        XCTAssertEqual(engine.started?.wait(timeout: .now() + 5), .success)
        let released = expectation(description: "released")
        session.finish(token) { released.fulfill() }
        engine.proceed?.signal()
        wait(for: [released], timeout: 5)
        XCTAssertEqual(log.all, ["activate", "start a", "ran a true", "stop a", "deactivate"])
    }

    func testFailedActivationReportsAndNeverStartsTheEngine() {
        let log = Log()
        let queue = DispatchQueue(label: "live-audio-test")
        let session = makeSession(log, queue: queue, activationFails: true)
        let token = session.begin()
        let ran = expectation(description: "ran")
        session.run(FakeEngine("a", log), token: token, inputRate: 24000) { ok in log.add("ran a \(ok)"); ran.fulfill() }
        wait(for: [ran], timeout: 5)
        let released = expectation(description: "released")
        session.finish(token) { released.fulfill() }
        wait(for: [released], timeout: 5)
        XCTAssertEqual(log.all, ["activate", "ran a false"])
    }

    func testFailedEngineStartReportsAndReleasesTheSession() {
        let log = Log()
        let queue = DispatchQueue(label: "live-audio-test")
        let session = makeSession(log, queue: queue)
        let engine = FakeEngine("a", log)
        engine.fails = true
        let token = session.begin()
        let ran = expectation(description: "ran")
        session.run(engine, token: token, inputRate: 24000) { ok in log.add("ran a \(ok)"); ran.fulfill() }
        wait(for: [ran], timeout: 5)
        let released = expectation(description: "released")
        session.finish(token) { released.fulfill() }
        wait(for: [released], timeout: 5)
        XCTAssertEqual(log.all, ["activate", "start a", "ran a false", "deactivate"])
    }

    func testFinishReleasesEngineReferenceBeforeDeactivatingSession() {
        let log = Log()
        let queue = DispatchQueue(label: "live-audio-test")
        let session = makeSession(log, queue: queue)
        let token = session.begin()
        let ran = expectation(description: "ran")
        do {
            let engine = FakeEngine("a", log)
            engine.logDeinit = true
            session.run(engine, token: token, inputRate: 24000) { ok in log.add("ran a \(ok)"); ran.fulfill() }
        }
        wait(for: [ran], timeout: 5)
        let released = expectation(description: "released")
        session.finish(token) { released.fulfill() }
        wait(for: [released], timeout: 5)
        XCTAssertEqual(log.all, ["activate", "start a", "ran a true", "stop a", "deinit a", "deactivate"])
    }

    func testBeginThenFinishBeforeRunStillDeactivatesSession() {
        let log = Log()
        let queue = DispatchQueue(label: "live-audio-test")
        let session = makeSession(log, queue: queue)
        let token = session.begin()
        // Wait for begin() to activate on the serial queue before calling finish().
        let activated = expectation(description: "activated")
        queue.async { activated.fulfill() }
        wait(for: [activated], timeout: 5)
        let released = expectation(description: "released")
        session.finish(token) { released.fulfill() }
        wait(for: [released], timeout: 5)
        XCTAssertEqual(log.all, ["activate", "deactivate"])
    }
}

final class LiveAudioTeardownTests: XCTestCase {
    private final class FakeGraph: LiveAudioGraph, @unchecked Sendable {
        private let lock = NSLock()
        private var events: [String] = []
        var failStartEngine = false
        private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 1, interleaved: false)!

        var allEvents: [String] { lock.lock(); defer { lock.unlock() }; return events }
        private func record(_ event: String) { lock.lock(); events.append(event); lock.unlock() }

        func setVoiceProcessingEnabled(_ enabled: Bool) throws { record("vp:\(enabled)") }
        func inputFormat() -> AVAudioFormat { format }
        func attachAndConnectPlayer(format: AVAudioFormat) { record("attach") }
        func removeInputTap() { record("removeTap") }
        func installInputTap(bufferSize: AVAudioFrameCount, format: AVAudioFormat, block: @escaping AVAudioNodeTapBlock) { record("installTap") }
        func prepare() { record("prepare") }
        func startEngine() throws {
            record("startEngine")
            if failStartEngine { throw LiveVoiceError.failed("audio") }
        }
        func playPlayer() { record("playPlayer") }
        func schedulePlayback(_ buffer: AVAudioPCMBuffer) {}
        func flushPlayer() {}
        func stopPlayer() { record("stopPlayer") }
        func stopEngine() { record("stopEngine") }
        func detachPlayerIfAttached() { record("detach") }
        func resetEngine() { record("resetEngine") }
    }

    func testStopDisablesVoiceProcessingDetachesPlayerAndResetsEngine() throws {
        let graph = FakeGraph()
        let audio = LiveAudio(onChunk: { _ in }, onLevel: { _ in }, graph: graph, isMicrophoneAvailable: { true })
        try audio.start(inputRate: 24000)
        audio.stop()
        // Repeat stop is a safe no-op.
        audio.stop()
        XCTAssertEqual(
            graph.allEvents,
            ["vp:true", "attach", "removeTap", "installTap", "prepare", "startEngine", "playPlayer",
             "removeTap", "stopPlayer", "stopEngine", "vp:false", "detach", "resetEngine"]
        )
    }

    func testFailedStartStillResetsEngine() {
        let graph = FakeGraph()
        graph.failStartEngine = true
        let audio = LiveAudio(onChunk: { _ in }, onLevel: { _ in }, graph: graph, isMicrophoneAvailable: { true })
        XCTAssertThrowsError(try audio.start(inputRate: 24000))
        XCTAssertEqual(
            Array(graph.allEvents.suffix(6)),
            ["removeTap", "stopPlayer", "stopEngine", "vp:false", "detach", "resetEngine"]
        )
    }

    func testDeactivateAudioSessionResetsCategoryAndRetriesOnBusy() {
        var events: [String] = []
        var attempts = 0
        var sleeps = 0
        let ok = LiveAudioSession.Backend.deactivateAudioSession(
            resetCategory: { events.append("resetCategory") },
            setActiveFalse: {
                attempts += 1
                events.append("setActiveFalse:\(attempts)")
                if attempts < 3 {
                    throw NSError(domain: NSOSStatusErrorDomain, code: Int(AVAudioSession.ErrorCode.isBusy.rawValue))
                }
            },
            sleep: { _ in sleeps += 1 },
            maxAttempts: 3
        )
        XCTAssertTrue(ok)
        XCTAssertEqual(sleeps, 2)
        XCTAssertEqual(events, ["resetCategory", "setActiveFalse:1", "setActiveFalse:2", "setActiveFalse:3"])
    }
}

@MainActor final class LiveCallBarWindowTests: XCTestCase {
    func testFirstCallFrameUsesTranscriptBeforeKeyboardWithEarlyAndLateAnchor() async throws {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            throw XCTSkip("No window scene in the test host.")
        }
        let harness = ChatHarness()
        try await harness.launch()
        let companion = CompanionModel(browse: harness.browse)
        let session = LiveAudioSession(backend: .init(activate: {}, deactivate: {}))
        let live = LiveVoice(companion: companion, speech: CompanionVoice(), audioSession: session)
        var permission: CheckedContinuation<Bool, Never>?
        live.requestRecordPermission = { await withCheckedContinuation { permission = $0 } }
        let window = UIWindow(windowScene: scene)
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        root.view.layoutIfNeeded()
        defer {
            live.end()
            permission?.resume(returning: false)
            window.isHidden = true
            window.rootViewController = nil
        }

        // Keep Connecting on screen without opening a permission prompt, keyboard or network session.
        live.toggle(companionID: "juniper")
        try await waitUntil("connecting") { permission != nil }
        let safe = root.view.safeAreaLayoutGuide.layoutFrame
        let pane = CGRect(x: safe.minX, y: safe.minY + 104, width: safe.width, height: safe.height - 168)
        for late in [false, true] {
            let pill = LivePillState()
            if !late { pill.transcriptFrame = pane }
            let anchor = LiveCallBar.Anchor()
            root.view.addSubview(anchor)
            defer { anchor.tearDown(); anchor.removeFromSuperview() }
            var frames: [CGRect] = []
            var waiting = false
            anchor.content = LiveCallBarContent(live: live, companion: companion, pill: pill, companionOnTop: true, open: { _ in },
                                                onFrame: { frame in
                                                    if frame.isNull { waiting = true }
                                                    else if !frame.isEmpty { frames.append(frame) }
                                                })
            anchor.covered = false
            anchor.call = true
            anchor.refresh()
            if late {
                try await waitUntil("waiting for the transcript") { waiting || !frames.isEmpty }
                XCTAssertTrue(waiting)
                XCTAssertTrue(frames.isEmpty, "Do not draw over the header before the transcript is measured")
                pill.transcriptFrame = pane
            }
            // Keep every measurement, including any delayed fallback before the correct frame.
            try await waitUntil("first rendered call bar") { !frames.isEmpty }
            let first = try XCTUnwrap(frames.first)
            XCTAssertEqual(first.minY, pane.minY, accuracy: 1)
            XCTAssertEqual(first.midX, pane.midX, accuracy: 1)
            XCTAssertEqual(first.width, min(444, pane.width), accuracy: 1)
            XCTAssertGreaterThanOrEqual(first.height, 56)
            XCTAssertLessThanOrEqual(first.maxY, pane.maxY)
            XCTAssertTrue(window.isKeyWindow)

            waiting = false
            pill.transcriptFrame = nil
            try await waitUntil("lost anchor clears the touch target") { waiting }
            XCTAssertTrue(frames.allSatisfy { abs($0.minY - pane.minY) <= 1 })
        }

        // Away from the companion the same call still needs controls without a transcript.
        let global = LiveCallBar.Anchor()
        root.view.addSubview(global)
        defer { global.tearDown(); global.removeFromSuperview() }
        var globalFrame = CGRect.null
        global.content = LiveCallBarContent(live: live, companion: companion, pill: LivePillState(),
                                            companionOnTop: false, open: { _ in }, onFrame: { globalFrame = $0 })
        global.covered = false
        global.call = true
        global.refresh()
        try await waitUntil("app-wide call bar") { !globalFrame.isEmpty }
        XCTAssertEqual(globalFrame.minY, safe.minY, accuracy: 1)
        await harness.close()
    }

    #if targetEnvironment(simulator)
    func testRenderedMutedPillStaysInWindowAcrossStartsAndCaptionToggles() async throws {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            throw XCTSkip("No window scene in the test host.")
        }
        let harness = ChatHarness()
        try await harness.launch()
        let companion = CompanionModel(browse: harness.browse)
        let live = LiveVoice(companion: companion, speech: CompanionVoice())
        let pill = LivePillState()
        let window = UIWindow(windowScene: scene)
        let root = UIHostingController(rootView: VStack(spacing: 0) {
            Text("Juniper").frame(height: 104)
            Color.clear.liveTranscriptAnchor()
            Text("Composer").frame(height: 64)
        }.environment(pill))
        window.rootViewController = root
        window.makeKeyAndVisible()
        let anchor = LiveCallBar.Anchor()
        root.view.addSubview(anchor)
        defer {
            anchor.tearDown()
            window.isHidden = true
            window.rootViewController = nil
        }
        anchor.covered = false
        anchor.content = LiveCallBarContent(live: live, companion: companion, pill: pill, companionOnTop: true, open: { _ in },
                                            onFrame: { [weak anchor] frame in anchor?.barMoved(frame) })

        // Read UIKit's actual descendant bounds, independently of the touch rectangle or SwiftUI preferences.
        func marker(in view: UIView) -> UIView? {
            if view is LiveWindowFrame.Marker { return view }
            for child in view.subviews {
                if let found = marker(in: child) { return found }
            }
            return nil
        }

        // Showing this window has blocked a CI simulator's main thread for up to 13 seconds.
        try await waitUntil("transcript attached", timeout: 20) { pill.transcriptFrame?.isEmpty == false }
        let pane = try XCTUnwrap(pill.transcriptFrame)
        XCTAssertEqual(pane.minY, window.safeAreaInsets.top + 104, accuracy: 1)
        for start in 0..<4 {
            pill.captionsShown = start.isMultiple(of: 2)
            live.simulateMutedCall()
            anchor.call = true
            anchor.refresh()
            let overlay = try XCTUnwrap(anchor.bar)
            for step in 0..<3 {
                if step > 0 { pill.captionsShown.toggle() }
                let captions = pill.captionsShown
                try await waitUntil("start \(start), captions \(captions)", timeout: 20) {
                    !overlay.touchRect.isEmpty && (overlay.touchRect.height > 80) == captions
                }
                overlay.layoutIfNeeded()
                let view = try XCTUnwrap(marker(in: overlay))
                let frame = view.convert(view.bounds, to: overlay)
                XCTAssertEqual(frame.minY, pane.minY, accuracy: 1)
                XCTAssertEqual(frame.midX, pane.midX, accuracy: 1)
                XCTAssertEqual(frame.width, min(444, pane.width), accuracy: 1)
                XCTAssertEqual(frame.height > 80, captions)
                XCTAssertGreaterThanOrEqual(frame.height, 56)
                XCTAssertLessThanOrEqual(frame.maxY, pane.maxY)
                XCTAssertTrue(overlay.bounds.insetBy(dx: -1, dy: -1).contains(frame))
                XCTAssertTrue(window.isKeyWindow)
            }
            live.end()
            anchor.call = false
            anchor.refresh()
            XCTAssertTrue(overlay.isHidden)
        }
        await harness.close()
    }
    #endif

    func testPhoneAndTabletContentKeepsItsGeometryThroughCallAndCaptionChanges() async throws {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            throw XCTSkip("No window scene in the test host.")
        }
        let harness = ChatHarness()
        try await harness.launch()
        let companion = CompanionModel(browse: harness.browse)
        let live = LiveVoice(companion: companion, speech: CompanionVoice())
        let pill = LivePillState()
        for size in [CGSize(width: 390, height: 844), CGSize(width: 840, height: 1180)] {
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(origin: .zero, size: size)
            let root = UIViewController()
            root.additionalSafeAreaInsets = UIEdgeInsets(top: 7, left: 0, bottom: 11, right: 0)
            window.rootViewController = root
            let header = UILabel(), tabs = UILabel(), composer = UITextField(), transcript = UIScrollView()
            header.text = "Juniper"; tabs.text = "Chat · Needs you · More"; composer.text = "Keep my draft"
            transcript.contentSize = CGSize(width: size.width, height: 3000)
            let stack = UIStackView(arrangedSubviews: [header, tabs, transcript, composer])
            stack.axis = .vertical
            stack.translatesAutoresizingMaskIntoConstraints = false
            root.view.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.topAnchor.constraint(equalTo: root.view.safeAreaLayoutGuide.topAnchor),
                stack.bottomAnchor.constraint(equalTo: root.view.safeAreaLayoutGuide.bottomAnchor),
                stack.leadingAnchor.constraint(equalTo: root.view.safeAreaLayoutGuide.leadingAnchor),
                stack.trailingAnchor.constraint(equalTo: root.view.safeAreaLayoutGuide.trailingAnchor),
                header.heightAnchor.constraint(equalToConstant: 56), tabs.heightAnchor.constraint(equalToConstant: 48),
                composer.heightAnchor.constraint(equalToConstant: 64)
            ])
            let anchor = LiveCallBar.Anchor()
            root.view.addSubview(anchor)
            anchor.content = LiveCallBarContent(live: live, companion: companion, pill: pill, companionOnTop: true, open: { _ in }, onFrame: { _ in })
            anchor.covered = false
            window.makeKeyAndVisible()
            root.view.layoutIfNeeded()
            transcript.contentOffset = CGPoint(x: 0, y: 180)
            let views: [UIView] = [header, tabs, transcript, composer]
            let frames = views.map { $0.convert($0.bounds, to: window) }
            let originalInsets = root.additionalSafeAreaInsets
            let offset = transcript.contentOffset
            // These are the measured pill-only / captions-on / captions-off frames sent by the real overlay.
            anchor.call = true
            anchor.refresh()
            for height in [CGFloat(56), 132, 56] {
                pill.captionsShown = height > 56
                anchor.refresh()
                anchor.barMoved(CGRect(x: max(0, (size.width - 420) / 2), y: window.safeAreaInsets.top, width: min(420, size.width), height: height))
                root.view.layoutIfNeeded()
                XCTAssertEqual(root.additionalSafeAreaInsets, originalInsets)
                XCTAssertEqual(views.map { $0.convert($0.bounds, to: window) }, frames)
                XCTAssertEqual(transcript.contentOffset, offset)
                XCTAssertEqual(composer.text, "Keep my draft")
                XCTAssertTrue(window.isKeyWindow, "Overlay must not take keyboard focus")
            }
            anchor.call = false
            anchor.refresh()
            root.view.layoutIfNeeded()
            XCTAssertEqual(root.additionalSafeAreaInsets, originalInsets)
            XCTAssertEqual(views.map { $0.convert($0.bounds, to: window) }, frames)
            XCTAssertEqual(transcript.contentOffset, offset)
            anchor.tearDown()
            window.isHidden = true
            window.rootViewController = nil
        }
        await harness.close()
    }

    func testOnlyTheBarTakesTouchesAndTheWindowNeverBecomesKey() {
        let window = LiveCallBarWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        XCTAssertFalse(window.canBecomeKey)
        XCTAssertFalse(window.accessibilityViewIsModal)
        XCTAssertNil(window.hitTest(CGPoint(x: 100, y: 400), with: nil), "nothing to hit before the bar is measured")
        window.touchRect = CGRect(x: 40, y: 59, width: 310, height: 56)
        XCTAssertNil(window.hitTest(CGPoint(x: 10, y: 80), with: nil), "touches beside the pill reach the app")
        XCTAssertNil(window.hitTest(CGPoint(x: 100, y: 400), with: nil), "touches below the bar reach the app")
        XCTAssertNil(window.hitTest(CGPoint(x: 100, y: 20), with: nil), "and so do touches above it")
    }
}

/// A Live call keeps going while verde is in the background, like a phone call.
final class LiveBackgroundTests: XCTestCase {
    func testAppDeclaresBackgroundAudio() {
        let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String]
        XCTAssertEqual(modes, ["audio"])
    }
}

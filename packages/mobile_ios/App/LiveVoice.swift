import AVFoundation
import Foundation
import Observation
import UIKit

/// Hands microphone chunks from the audio thread to the socket once the session accepts audio.
final class LiveUplink: @unchecked Sendable {
    private let lock = NSLock()
    private var socket: URLSessionWebSocketTask?
    private var proto: RealtimeProtocol?
    private var ready = false

    func attach(_ socket: URLSessionWebSocketTask, _ proto: RealtimeProtocol, ready: Bool) {
        lock.lock(); self.socket = socket; self.proto = proto; self.ready = ready; lock.unlock()
    }
    func markReady() { lock.lock(); ready = true; lock.unlock() }
    func detach() { lock.lock(); socket = nil; proto = nil; ready = false; lock.unlock() }

    func send(audio: Data) {
        lock.lock()
        let socket = ready ? self.socket : nil
        let message = socket == nil ? nil : proto?.audio(audio)
        lock.unlock()
        guard let socket, let message else { return }
        socket.send(.string(message)) { _ in }
    }
}

/*
 * Real-time voice conversation with the Companion (xAI Grok Voice, OpenAI Realtime, Gemini Live).
 * The desktop mints a short-lived provider token (`voice_session_create`); the phone talks to the
 * provider directly over a WebSocket and runs the session's tools against the existing models.
 * Tokens, keys, audio and transcripts are never logged or stored.
 */
@MainActor @Observable
final class LiveVoice {
    enum Phase: Equatable { case idle, connecting, live, failed(String) }

    static let silenceLimit: TimeInterval = 120
    static let captionLimit = 400
    static let maxReconnects = 3

    private(set) var phase: Phase = .idle
    private(set) var userCaption = ""
    private(set) var assistantCaption = ""
    private(set) var inputLevel: Double = 0
    private(set) var outputLevel: Double = 0
    /// "Grok · Ara" etc.
    private(set) var label = ""
    /// A non-fatal provider message.
    private(set) var notice: String?
    private(set) var muted = false

    func setMuted(_ value: Bool) {
        muted = value
        audio?.muted = value
        if value { inputLevel = 0 }
    }

    var active: Bool { phase == .connecting || phase == .live }
    /// The host's live-voice support flag from the core's `voice` projection (defaults true until loaded).
    /// Reads the snapshot (so views observe it) but decodes it only when it changed.
    var supported: Bool { supportMemo.supported(companion.browse.session?.store.snapshots["voice"]) }
    @ObservationIgnored private var supportMemo = LiveSupportMemo()
    /// Companion targeted by the active/connecting live voice session.
    private(set) var activeCompanionID: String?
    /// Injectable microphone-permission request (for deterministic tests).
    @ObservationIgnored var requestRecordPermission: @MainActor () async -> Bool = {
        await SystemPrompts.shared.run { await AVAudioApplication.requestRecordPermission() }
    }
    @ObservationIgnored private var startingGeneration: Int?
    @ObservationIgnored private var startTask: Task<Void, Never>?
    var failure: String? { if case .failed(let message) = phase { return message }; return nil }
    /// The failure is fixed in Companion settings (no voice key, or a rejected one), not by retrying.
    private(set) var failureNeedsSetup = false

    @ObservationIgnored private var statusHostID: String?
    @ObservationIgnored private var statusTarget: LiveVoiceCompanion?
    @ObservationIgnored let companion: CompanionModel
    @ObservationIgnored let speech: CompanionVoice
    @ObservationIgnored private let uplink = LiveUplink()
    @ObservationIgnored private var socket: URLSessionWebSocketTask?
    @ObservationIgnored private var proto: RealtimeProtocol?
    @ObservationIgnored private var audio: LiveAudio?
    @ObservationIgnored private let audioSession: LiveAudioSession
    /// This call's hold on the audio session, from `begin` until teardown hands it back.
    @ObservationIgnored private var audioToken: Int?
    @ObservationIgnored private var audioRunning = false
    /// The provider accepts audio (Gemini after setup; the others at once).
    @ObservationIgnored private var sessionReady = false
    /// Releases still running on the audio queue; push-to-talk waits for them.
    @ObservationIgnored private var releasing = 0
    @ObservationIgnored private var receiver: Task<Void, Never>?
    @ObservationIgnored private var watchdog: Task<Void, Never>?
    @ObservationIgnored private var watchers: [Task<Void, Never>] = []
    @ObservationIgnored private let handoffCalls = LiveHandoffCalls()
    @ObservationIgnored private let responseGate = LiveResponseGate()
    /// The request the voice last read out. A yes counts only for that one.
    @ObservationIgnored private var reading = ApprovalReading()
    @ObservationIgnored private var acceptedRequests = Set<String>()
    @ObservationIgnored private var answeredCalls = Set<String>()
    @ObservationIgnored private var transcript: TranscriptModel?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var replyRevision = 0
    @ObservationIgnored private var latestRequestID: String?
    @ObservationIgnored private var supersededRequests = Set<String>()
    @ObservationIgnored private var callEpoch = 0
    @ObservationIgnored private var reconnects = 0
    /// xAI conversation a reconnect resumes (`conversation.created`). Never logged.
    @ObservationIgnored private var conversationID: String?
    /// Opened with `conversationID` and not confirmed by the provider yet: a refusal starts fresh.
    @ObservationIgnored private var resuming = false
    @ObservationIgnored private var requestedVoice = ""
    @ObservationIgnored private var lastActivity = Date()
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    /// The conversation as text, saved into the companion chat (never audio).
    @ObservationIgnored private var record: LiveTranscript?
    @ObservationIgnored private var lastSaved = Date()
    @ObservationIgnored private var saving = false
    /// An ended call with lines the desktop hasn't stored, and the companion it was with.
    private struct EndedCall {
        var record: LiveTranscript
        let host: String?
        let companion: String?
    }
    /// Kept until stored (no chat yet, a refused save, no connection); in memory only.
    @ObservationIgnored private var ended: [EndedCall] = []
    @ObservationIgnored private var saver: Task<Void, Never>?
    /// The first pause before another try; it doubles up to `maxSaveRetry`.
    @ObservationIgnored var saveRetry: Duration = .seconds(5)
    static let maxSaveRetry: Duration = .seconds(60)
    static let saveInterval: TimeInterval = 120

    init(companion: CompanionModel, speech: CompanionVoice, audioSession: LiveAudioSession = .shared) {
        self.companion = companion
        self.speech = speech
        self.audioSession = audioSession
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let began = raw.flatMap { AVAudioSession.InterruptionType(rawValue: $0) } == .began
            Task { @MainActor in if began { self?.end() } }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.end() }
        })
    }

    #if targetEnvironment(simulator)
    /// Render the connected controls in simulator tests without a provider or audio session.
    func simulateMutedCall() {
        phase = .live
        setMuted(true)
    }
    #endif

    // MARK: Lifecycle

    /// S46: Connecting shows in the same transaction as the tap, and a stale dictation notice
    /// ("Didn't catch that") goes with it.
    func toggle(companionID: String? = nil) {
        if active { end(); return }
        speech.notice = nil
        connectingNow()
        generation += 1
        let expected = generation
        startTask?.cancel()
        startTask = Task { [weak self] in
            await self?.start(companionID: companionID, expectedGeneration: expected)
        }
    }

    /// Shows Connecting at once; `start` then runs from that state.
    private func connectingNow() {
        guard phase != .connecting else { return }
        phase = .connecting
        notice = nil
    }

    func start(companionID: String? = nil) async {
        await start(companionID: companionID, expectedGeneration: nil)
    }

    private func start(companionID: String?, expectedGeneration: Int?) async {
        if let expectedGeneration {
            guard expectedGeneration == generation, !Task.isCancelled else { return }
        }
        // `toggle` may already show Connecting; only a start in progress or a live call stops this one.
        guard startingGeneration == nil && phase != .live else { return }
        let current: Int
        if let expectedGeneration {
            current = expectedGeneration
        } else {
            generation += 1
            current = generation
        }
        startingGeneration = current
        defer { if startingGeneration == current { startingGeneration = nil } }
        let targetCompanionID = companionID ?? companion.active?.id
        activeCompanionID = targetCompanionID
        statusHostID = companion.browse.hostID
        statusTarget = nil
        // Suspended first: push-to-talk and reading aloud stop without deactivating the session on
        // the main thread, since Live takes it over.
        speech.suspended = true
        speech.cancel()
        speech.stopSpeaking()
        phase = .connecting
        userCaption = ""; assistantCaption = ""; notice = nil; setMuted(false)
        reconnects = 0
        conversationID = nil
        resuming = false
        record = nil
        lastSaved = Date()
        audioRunning = false
        sessionReady = false
        releaseAudio()
        // The session activates on the audio queue while permission is checked and the host mints
        // the provider token; teardown hands it back on every path.
        audioToken = audioSession.begin()
        guard await requestRecordPermission() else {
            if current == generation && !Task.isCancelled { fail("Allow Microphone access for verde in Settings to talk live.") }
            return
        }
        guard current == generation, !Task.isCancelled else { return }
        do {
            let session = try await LiveVoiceClient(browse: companion.browse).createSession(companionID: targetCompanionID ?? companion.active?.id)
            guard current == generation, !Task.isCancelled else { return }
            statusTarget = session.companion
            try connect(session, generation: current)
        } catch LiveVoiceError.failed(let code) {
            if current == generation && !Task.isCancelled {
                fail(code == "audio" ? "Couldn't start the microphone." : liveVoiceMessage(code), needsSetup: liveVoiceNeedsSetup(code))
            }
        } catch {
            if current == generation && !Task.isCancelled { fail(liveVoiceMessage(nil)) }
        }
    }

    /// Ends the conversation (Stop, background, interruption or two minutes of silence).
    func end() {
        flushTranscript(final: true)
        teardown()
        phase = .idle
        resumeSpeechIfIdle()
    }

    /// Closes a failed call's notice.
    func dismissFailure() {
        if failure != nil { phase = .idle }
    }

    private func fail(_ message: String, needsSetup: Bool = false) {
        flushTranscript(final: true)
        teardown()
        failureNeedsSetup = needsSetup
        phase = .failed(message)
        resumeSpeechIfIdle()
    }

    // MARK: Transcript

    /// Seconds of a clock that never jumps.
    private var steady: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private var now: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    private func note(_ text: String) { record?.system(text, at: now) }

    /// Saves finished, unsaved lines into the companion chat. During the session this waits while a
    /// companion turn is streaming there; at the end everything goes (`keep`). Saves are idempotent by key.
    private func flushTranscript(final: Bool) {
        guard var current = record else { return }
        if final {
            current.finish()
            record = nil
            keep(current, host: statusHostID, companion: activeCompanionID)
            return
        }
        if companion.conversationBusy || saving { return }
        let lines = current.unsaved
        guard !lines.isEmpty else { return }
        lastSaved = Date()
        saving = true
        let sessionID = current.sessionID
        let companion = self.companion
        let target = activeCompanionID, host = statusHostID
        Task { [weak self] in
            if let conversation = await companion.chat(of: target, host: host) {
                let client = LiveVoiceClient(browse: companion.browse)
                for batch in transcriptBatches(lines) {
                    guard await client.saveTranscript(workspaceID: conversation.workspace, threadID: conversation.thread,
                                                      sessionID: sessionID, lines: batch) else { break }
                    if let key = batch.last?.key, self?.record?.sessionID == sessionID { self?.record?.markSaved(through: key) }
                }
            }
            self?.saving = false
        }
    }

    /// Saves an ended call, trying again until the desktop has every line. Lines keep their keys, so
    /// a save whose answer was lost doesn't store them twice.
    func keep(_ record: LiveTranscript, host: String?, companion id: String?) {
        guard !record.unsaved.isEmpty else { return }
        ended.append(EndedCall(record: record, host: host, companion: id))
        guard saver == nil else { return }
        saver = Task { [weak self] in
            var pause = self?.saveRetry ?? Self.maxSaveRetry
            while let self {
                await self.saveEnded()
                if self.ended.isEmpty { self.saver = nil; return }
                try? await Task.sleep(for: pause)
                pause = min(pause * 2, Self.maxSaveRetry)
            }
        }
    }

    private func saveEnded() async {
        for call in ended {
            guard let chat = await companion.chat(of: call.companion, host: call.host) else { continue }
            let client = LiveVoiceClient(browse: companion.browse)
            for batch in transcriptBatches(call.record.unsaved) {
                guard companion.browse.hostID == call.host, let key = batch.last?.key,
                      await client.saveTranscript(workspaceID: chat.workspace, threadID: chat.thread,
                                                  sessionID: call.record.sessionID, lines: batch),
                      let index = ended.firstIndex(where: { $0.record.sessionID == call.record.sessionID }) else { break }
                ended[index].record.markSaved(through: key)
            }
        }
        ended.removeAll { $0.record.unsaved.isEmpty }
    }

    private func teardown() {
        callEpoch += 1
        replyRevision += 1
        activeCompanionID = nil
        statusHostID = nil
        statusTarget = nil
        latestRequestID = nil
        supersededRequests.removeAll()
        generation += 1
        startTask?.cancel(); startTask = nil
        startingGeneration = nil
        receiver?.cancel(); receiver = nil
        watchdog?.cancel(); watchdog = nil
        watchers.forEach { $0.cancel() }; watchers = []
        handoffCalls.clear(); acceptedRequests = []
        socket?.cancel(with: .goingAway, reason: nil); socket = nil
        uplink.detach()
        audio = nil
        audioRunning = false
        sessionReady = false
        releaseAudio()
        proto = nil
        transcript?.setVisible(false); transcript = nil
        inputLevel = 0; outputLevel = 0
    }

    /// Hands the call's audio back; the engine stops and the session deactivates on the audio queue.
    private func releaseAudio() {
        guard let token = audioToken else { return }
        audioToken = nil
        releasing += 1
        audioSession.finish(token) { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.releasing -= 1
                self.resumeSpeechIfIdle()
            }
        }
    }

    /// Push-to-talk and spoken replies come back once no call holds or is still releasing the session.
    private func resumeSpeechIfIdle() {
        if !active && releasing == 0 { speech.suspended = false }
    }

    private func audioStarted(_ started: LiveAudio, _ ok: Bool) {
        guard started === audio else { return }
        guard ok else { return fail("Couldn't start the microphone.") }
        audioRunning = true
        goLiveIfReady()
    }

    /// Live once the microphone runs and the provider accepts audio.
    private func goLiveIfReady() {
        guard phase == .connecting, audioRunning, sessionReady else { return }
        phase = .live
        UIImpactFeedbackGenerator(style: .soft).impactOccurred()
    }

    private func connect(_ session: LiveVoiceSession, generation current: Int) throws {
        answeredCalls = []
        // A new conversation knows nothing of an earlier reading.
        reading.clear()
        responseGate.reset()
        let proto = RealtimeProtocol(protocolName: session.protocolName, provider: session.provider)
        // A reconnect resumes the xAI conversation, so the model keeps its context.
        var address = session.websocket_url
        resuming = false
        requestedVoice = session.voice
        if proto.kind == .openAIRealtime(ga: false), let id = conversationID {
            address = resumeURL(address, conversationID: id)
            resuming = true
        }
        guard let url = URL(string: address) else { throw LiveVoiceError.failed("voice_provider_unavailable") }
        var request = URLRequest(url: url)
        if session.auth == "bearer" { request.setValue("Bearer " + session.token, forHTTPHeaderField: "Authorization") }
        let socket = URLSession.shared.webSocketTask(with: request)
        socket.maximumMessageSize = 16 << 20
        socket.resume()
        self.socket = socket
        self.proto = proto
        let providerLabel = LiveVoiceClient(browse: companion.browse).view?.providers.first { $0.id == session.provider }?.label
            ?? session.provider.capitalized
        label = [providerLabel, session.voice].filter { !$0.isEmpty }.joined(separator: " · ")
        if record == nil {
            record = LiveTranscript(sessionID: UUID().uuidString, companionName: callCompanionName ?? "Companion",
                                    providerLabel: providerLabel)
        }
        uplink.attach(socket, proto, ready: !proto.waitsForSetup)
        sessionReady = !proto.waitsForSetup
        send(proto.setup(instructions: session.instructions, model: session.model, voice: session.voice, tools: session.tools,
                         reasoningEffort: session.reasoning_effort, keyterms: session.keyterms))
        if audio == nil {
            guard let token = audioToken else { throw LiveVoiceError.failed("audio") }
            let uplink = self.uplink
            let audio = LiveAudio(onChunk: { chunk in uplink.send(audio: chunk) },
                                  onLevel: { [weak self] level in Task { @MainActor in self?.heard(level) } })
            audio.muted = muted
            self.audio = audio
            // The engine starts on the audio queue; the UI keeps running meanwhile.
            audioSession.run(audio, token: token, inputRate: proto.inputRate) { [weak self] ok in
                Task { @MainActor in self?.audioStarted(audio, ok) }
            }
        }
        receiver = Task { [weak self] in await self?.receive(socket, generation: current) }
        goLiveIfReady()
        lastActivity = Date()
        startWatchdog(current)
    }

    private func reconnect(_ current: Int) async {
        guard current == generation, reconnects < Self.maxReconnects else { return fail("The live connection ended.") }
        reconnects += 1
        phase = .connecting
        proto = nil
        sessionReady = false
        generation += 1
        let next = generation
        receiver?.cancel()
        socket?.cancel(with: .goingAway, reason: nil); socket = nil
        uplink.detach()
        do {
            let session = try await LiveVoiceClient(browse: companion.browse).createSession(companionID: activeCompanionID ?? companion.active?.id)
            guard next == generation else { return }
            try connect(session, generation: next)
        } catch LiveVoiceError.failed(let code) {
            if next == generation { fail(liveVoiceMessage(code)) }
        } catch {
            if next == generation { fail(liveVoiceMessage(nil)) }
        }
    }

    private func startWatchdog(_ current: Int) {
        watchdog?.cancel()
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard let self, current == self.generation else { return }
                if Date().timeIntervalSince(self.lastActivity) > Self.silenceLimit { self.end(); return }
                self.record?.tick(now: self.now)
                if Date().timeIntervalSince(self.lastSaved) > Self.saveInterval { self.flushTranscript(final: false) }
            }
        }
    }

    // MARK: Socket

    private func send(_ message: String) {
        socket?.send(.string(message)) { _ in }
    }

    /// Results and findings are ordered, and failed writes leave the relay pending for reconnect.
    private func sendMessages(_ messages: [String], generation current: Int) async -> Bool {
        guard let socket, current == generation else { return false }
        do {
            for message in messages { try await socket.send(.string(message)) }
            return current == generation
        } catch { return false }
    }

    private func receive(_ socket: URLSessionWebSocketTask, generation current: Int) async {
        while !Task.isCancelled {
            let message: URLSessionWebSocketTask.Message
            do { message = try await socket.receive() } catch {
                guard current == generation, active else { return }
                // Gemini reconnects fresh; xAI only once it can resume the conversation.
                let resumable = conversationID != nil
                // Refused by the server rather than dropped by the network: the conversation can't be resumed.
                let status = (socket.response as? HTTPURLResponse)?.statusCode ?? 101
                if resuming && (status != 101 || socket.closeCode != .invalid) { conversationID = nil }
                if proto?.kind == .geminiLive || (proto?.kind == .openAIRealtime(ga: false) && resumable) {
                    await reconnect(current)
                } else { fail("The live connection ended.") }
                return
            }
            guard current == generation, let proto else { return }
            let text: String
            switch message {
            case .string(let value): text = value
            case .data(let value): text = String(decoding: value, as: UTF8.self)
            @unknown default: continue
            }
            for event in proto.parse(text) { handle(event, generation: current) }
        }
    }

    private func handle(_ event: RealtimeEvent, generation current: Int) {
        record?.tick(now: now)
        switch event {
        case .ready:
            uplink.markReady()
            sessionReady = true
            goLiveIfReady()
        case .configured(let voice):
            resuming = false
            if !requestedVoice.isEmpty && voice.caseInsensitiveCompare(requestedVoice) != .orderedSame {
                notice = "That voice isn't available, so you're hearing \(voice)."
            }
            uplink.markReady()
            sessionReady = true
            goLiveIfReady()
        case .responseStarted:
            responseGate.started()
            reading.began()
        case .audio(let data):
            responseGate.started()
            outputLevel = audio?.play(data) ?? 0
            reading.audio(bytes: data.count, rate: proto?.outputRate ?? 24000, now: steady)
            lastActivity = Date()
        case .assistantText(let delta):
            responseGate.started()
            assistantCaption = String((assistantCaption + delta).suffix(Self.captionLimit))
            record?.assistant(delta, at: now)
            reading.said(delta)
            lastActivity = Date()
        case .userText(let text, let item):
            record?.user(text, final: true, cumulative: true, item: item, at: now)
            if !text.isEmpty { reading.userSpoke(now: steady) }
            userCaption = String((record?.currentUserText ?? "").suffix(Self.captionLimit))
            lastActivity = Date()
        case .userTextPartial(let text, let cumulative, let item):
            record?.user(text, final: false, cumulative: cumulative, item: item, at: now)
            if !text.isEmpty { reading.userSpoke(now: steady) }
            userCaption = String((record?.currentUserText ?? "").suffix(Self.captionLimit))
            lastActivity = Date()
        case .speechStarted, .interrupted:
            audio?.flush()
            outputLevel = 0
            reading.interrupted(now: steady)
            if event == .speechStarted {
                assistantCaption = ""
                record?.speechStarted()
            } else {
                record?.endResponse()
            }
            lastActivity = Date()
        case .toolCall(let id, let name, let arguments):
            guard id.isEmpty || !answeredCalls.contains(id) else { return }
            responseGate.called()
            let task = Task { [weak self] in
                guard let self else { return }
                guard id.isEmpty || !self.answeredCalls.contains(id) else {
                    guard current == self.generation else { return }
                    self.responseGate.dropped()
                    await self.askToGoOn(generation: current)
                    return
                }
                let output: String
                if name == LiveToolName.askCompanion {
                    output = await self.handoffCalls.result(id: id) { await self.runTool(name, arguments, generation: current) }
                } else { output = await self.runTool(name, arguments, generation: current) }
                // A new connection reset the gate; this call isn't one of its own.
                guard current == self.generation, let proto = self.proto else { return }
                await self.answer(id: id, proto.toolResult(id: id, name: name, output: output), output: output, generation: current)
                await self.askToGoOn(generation: current)
            }
            watchers.append(task)
        case .turnComplete:
            responseGate.finished()
            reading.ended()
            Task { [weak self] in await self?.askToGoOn(generation: current) }
            outputLevel = 0
            record?.endResponse(newTurn: proto?.kind == .geminiLive)
        case .goAway:
            Task { [weak self] in await self?.reconnect(current) }
        case .conversation(let id):
            conversationID = id
        case .error(let message):
            guard resuming else { notice = message; break }
            // The conversation couldn't be resumed: start a fresh one.
            resuming = false
            conversationID = nil
            Task { [weak self] in
                // The socket may have closed, and reconnected, meanwhile.
                guard let self, current == self.generation else { return }
                await self.reconnect(current)
            }
        }
    }

    /// Sends a tool call's result, the first of `messages`; the rest ask the model to go on.
    private func answer(id: String, _ messages: [String], output: String, generation current: Int) async {
        guard id.isEmpty || !answeredCalls.contains(id) else { return responseGate.dropped() }
        if !id.isEmpty { answeredCalls.insert(id) }
        guard await sendMessages(Array(messages.prefix(1)), generation: current) else {
            if current == generation {
                answeredCalls.remove(id)
                responseGate.dropped()
            }
            return
        }
        responseGate.answered(next: Array(messages.dropFirst()))
        if let result = jsonObject(output) as? [String: Any], result["accepted"] as? Bool == true,
           let request = result["request_id"] as? String { acceptedRequests.insert(request) }
    }

    /// Asks the model to go on after its tool calls, if that is due.
    private func askToGoOn(generation current: Int) async {
        guard current == generation else { return }
        let ask = responseGate.takeAsk()
        guard !ask.isEmpty else { return }
        if await !sendMessages(ask, generation: current), current == generation { responseGate.cancelRequested() }
    }

    private func heard(_ level: Double) {
        guard active else { return }
        inputLevel = muted ? 0 : level
        if level > 0.3 && !muted { lastActivity = Date() }
    }

    // MARK: Tools

    func runTool(_ name: String, _ raw: String, generation current: Int) async -> String {
        let args = toolArguments(raw)
        switch name {
        case LiveToolName.askCompanion:
            guard let request = stringArgument(args["request"]) else { return toolError("missing_request") }
            guard let conversation = await companion.chat(of: activeCompanionID, host: statusHostID), current == generation else { return toolError("no_companion_chat") }
            if boolArgument(args["supersedes_previous"]) == true,
               let prior = stringArgument(args["supersedes_request_id"]) ?? latestRequestID { supersededRequests.insert(prior) }
            let revision = replyRevision
            let epoch = callEpoch
            let id = UUID().uuidString
            latestRequestID = id
            let spoken = userCaption
            let prompt = request + (spoken.isEmpty ? "" : "\n\nLatest voice transcript (may contain transcription errors; the corrected request above takes precedence):\n" + spoken)
            let client = LiveVoiceClient(browse: companion.browse)
            do {
                let accepted = try await client.submitRequest(id: id, workspace: conversation.workspace, thread: conversation.thread, prompt: prompt)
                note("→ Asked \(callCompanionName ?? "the companion"): \(request)")
                watchers.append(Task { [weak self] in
                    await self?.relayRequest(client, id: id, turn: accepted.turn_id, task: request, epoch: epoch, revision: revision)
                })
                return jsonString(["accepted": true, "request_id": id, "turn_id": accepted.turn_id, "status": accepted.status])
            } catch LiveVoiceError.failed(let code) {
                if code == "delivery_uncertain" { return jsonString(["accepted": NSNull(), "request_id": id, "error": code]) }
                return jsonString(["accepted": false, "request_id": id, "error": code])
            } catch { return jsonString(["accepted": NSNull(), "request_id": id, "error": "delivery_uncertain"]) }
        case LiveToolName.stopCompanion:
            guard let conversation = await companion.chat(of: activeCompanionID, host: statusHostID) else { return toolError("no_companion_chat") }
            let model = companionTranscript(conversation)
            let client = LiveVoiceClient(browse: companion.browse)
            let requests = await client.requests()
            let turns = liveStopTurnIDs(
                requests: requests,
                workspace: conversation.workspace,
                thread: conversation.thread,
                transcriptWorkspace: model.workspaceID,
                transcriptThread: model.threadID,
                transcriptTurnID: model.state.turn?.turn_id
            )
            guard !turns.isEmpty else { return jsonString(["stopped": false, "error": "not_running"]) }
            replyRevision += 1
            var unconfirmed: [String] = []
            for turn in turns {
                do { try await client.cancelRequest(turn: turn) }
                catch { unconfirmed.append(turn) }
            }
            if !unconfirmed.isEmpty { return jsonString(["stopped": NSNull(), "error": "delivery_uncertain", "unconfirmed_turns": unconfirmed]) }
            return jsonString(["stopped": true])
        case LiveToolName.companionStatus:
            return await companion.liveStatus(companionID: activeCompanionID, hostID: statusHostID, target: statusTarget)
        case LiveToolName.decideApproval:
            guard let approve = boolArgument(args["approve"]) else { return toolError("missing_approve") }
            switch matchApproval(stringArgument(args["chat"]) ?? "", companion.needsYou) {
            case .ambiguous: return toolError("ambiguous")
            case .notFound:
                guard reading.request != nil else { return toolError("not_found") }
                reading.clear()
                return jsonString(["error": "request_gone", "say": approvalGone])
            case .found(let item): return await answerApproval(item, approve: approve, generation: current)
            }
        default:
            return toolError("unknown_tool")
        }
    }

    /// Answers the one request the voice spoke about. A yes counts only after the whole command was
    /// read out; until then it is offered to be read.
    private func answerApproval(_ item: NeedsYouItem, approve: Bool, generation current: Int) async -> String {
        let chat = item.id
        let heard = reading.answer(now: steady)
        let spoken = reading.chat == chat ? reading.request : nil
        let model = TranscriptModel(browse: companion.browse, workspaceID: item.workspaceID, threadID: item.threadID)
        model.start()
        model.setVisible(true)
        defer { model.setVisible(false) }
        let found = await model.openApproval()
        guard current == generation else { return toolError("not_pending") }
        guard let open = found, let host = model.host else {
            guard spoken != nil, let view = model.thread, !view.stale else { return toolError("not_pending") }
            reading.clear()
            return jsonString(["chat": item.title, "error": "request_gone", "say": approvalGone])
        }
        let offer = approvalOffer(open.request)
        let next = "Say this word for word, every symbol included, then stop and wait. Call decide_approval again only with the user's answer."
        if let spoken, spoken != open.key {
            reading.offer(chat: chat, request: open.key, required: offer.required)
            return jsonString(["chat": item.title, "error": "request_gone", "say": approvalGone + " There is a new one.\n" + offer.say, "next": next])
        }
        if approve {
            switch spoken == nil ? .unread : heard {
            case .counts: break
            case .wait: return jsonString(["chat": item.title, "error": "wait_for_the_answer"])
            case .unread, .never:
                reading.offer(chat: chat, request: open.key, required: offer.required)
                let never = reading.answer(now: steady) == .never
                let say = never && offer.required != nil ? "I could not read this request out in full. Open the chat to approve it. I can deny it for you." : offer.say
                return jsonString(["chat": item.title, "error": never ? "approve_in_the_chat" : "read_it_out_first", "say": say, "next": next])
            }
        }
        let target = ApprovalTarget(workspaceID: item.workspaceID, threadID: item.threadID, approval: open)
        var given: Operation?
        if case .sent(let id) = await decideApproval(host: host, target: target, decision: approve ? .approve : .deny) {
            given = await settledOperation(host: host, intentID: id)
        }
        guard given?.state == "succeeded" else {
            if staleApprovalError(given?.error) {
                reading.clear()
                return jsonString(["chat": item.title, "error": "request_gone", "say": approvalGone])
            }
            return jsonString(["chat": item.title, "error": "failed", "say": approvalUnconfirmed])
        }
        reading.clear()
        note((approve ? "✓ Approved " : "✕ Denied ") + item.title)
        return jsonString(["ok": true, "chat": item.title, "decision": approve ? "approved" : "denied",
                           "say": (approve ? "Allowed: " : "Denied: ") + (offer.command ?? item.title)])
    }

    private var callCompanionName: String? {
        liveCallCompanion(companions: companion.companions, active: companion.active, activeCompanionID: activeCompanionID)?.name
    }

    /// The companion chat, kept focused while Live runs so its replies stream in.
    private func companionTranscript(_ conversation: (workspace: String, thread: String)) -> TranscriptModel {
        if let transcript, transcript.workspaceID == conversation.workspace, transcript.threadID == conversation.thread { return transcript }
        transcript?.setVisible(false)
        let model = TranscriptModel(browse: companion.browse, workspaceID: conversation.workspace, threadID: conversation.thread)
        model.start()
        model.setVisible(true)
        transcript = model
        return model
    }

    /// Relay only the accepted turn; corrections and ended calls retire older relays.
    private func relayRequest(_ client: LiveVoiceClient, id: String, turn: String, task: String, epoch: Int, revision: Int) async {
        let start = ContinuousClock.now
        while !Task.isCancelled, epoch == callEpoch, revision == replyRevision, !supersededRequests.contains(id), ContinuousClock.now - start < .seconds(30 * 60) {
            if let result = await client.request(id), result.turn_id == turn, result.finished,
               epoch == callEpoch, revision == replyRevision, !supersededRequests.contains(id), acceptedRequests.contains(id), responseGate.isIdle, let proto, phase == .live {
                let body = result.reply.isEmpty ? (result.error_code == "reply_unavailable" ? "The reply could not be recovered. Do not repeat this task automatically." : "Request ended with status \(result.status).") : result.reply
                let connection = generation
                responseGate.requested()
                if await sendMessages(proto.inject("Request \(id), turn \(turn), task: \(String(task.prefix(2000)))\n" + companionUpdateText(body)), generation: connection) {
                    note("← \(callCompanionName ?? "Companion") replied")
                    return
                }
                if connection == generation { responseGate.cancelRequested() }
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }
}

/// Resolves the companion targeted by a live voice call without silently redirecting to a later UI selection.
func liveCallCompanion(companions: [CompanionRow], active: CompanionRow?, activeCompanionID: String?) -> CompanionRow? {
    if let activeCompanionID { return companions.first { $0.id == activeCompanionID } }
    return active
}

/// Collects turn ids to cancel for `stop_companion`, ignoring requests and transcripts for other companions.
func liveStopTurnIDs(
    requests: [LiveVoiceRequest],
    workspace: String,
    thread: String,
    transcriptWorkspace: String?,
    transcriptThread: String?,
    transcriptTurnID: String?
) -> Set<String> {
    var turns = Set(requests.filter {
        $0.workspace_id == workspace && $0.thread_id == thread &&
            ["sending", "queued", "running", "waiting_approval", "uncertain"].contains($0.status)
    }.map { $0.turn_id })
    if let transcriptTurnID, transcriptWorkspace == workspace, transcriptThread == thread {
        turns.insert(transcriptTurnID)
    }
    return turns
}

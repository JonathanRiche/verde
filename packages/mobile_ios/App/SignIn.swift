import Foundation
import Observation

/*
 * Browser sign-in (docs/web-sign-in.md): a browser asks to be let in to a computer, and a person
 * allows or denies it here. Each host's core reads, refreshes and expires the requests; this file
 * only decides which one is on screen. Nothing but a tap on Allow or Deny calls `answer`: a link, a
 * scanned code, a notification or an arriving request can only show the sheet.
 * Codes, addresses and logins stay in memory and are never logged.
 */

/// What to show: a tapped or scanned link, or a request named by a notification or a list row.
enum SignInOpen: Equatable {
    case link(String)
    case request(host: String, id: String)
}

/// Routing only, so a broken sign-in link isn't taken for a pairing link; the core reads the link itself.
func isSignInLink(_ text: String) -> Bool {
    guard let url = URL(string: text) else { return false }
    return url.scheme == "verde" && url.host == "signin"
}

/// Reads a sign-in link and finds its computer among the paired ones (`signin_link`, core-api.md §9).
func resolveSignInLink(_ request: SignInLinkRequest) -> SignInLink? {
    struct Selector: Encodable {
        let utility = "signin_link"
        let link: String
        let hosts: [SignInLinkHost]
    }
    guard let selector = try? JSONEncoder().encode(Selector(link: request.link, hosts: request.hosts)),
          let data = try? NativeHostCore.renderQuery(String(decoding: selector, as: UTF8.self)) else { return nil }
    return try? JSONDecoder().decode(SignInLinkQuery.self, from: data).data
}

enum SignInPhase: Equatable {
    /// Reading the request, or waiting for the connection.
    case loading
    /// The request is on screen; Allow and Deny work.
    case ask
    case allowed, denied
    /// Answered elsewhere, or its time is over.
    case gone
    /// This phone may not let browsers in.
    case refused
    /// The computer's Verde doesn't know browser sign-ins.
    case outdated
    /// The list couldn't be read.
    case failed
    case badLink, notPaired

    var final: Bool { [.allowed, .denied, .gone, .badLink, .notPaired].contains(self) }
}

/// The one sheet. It keeps the request it was opened for, whatever else arrives.
struct SignInPrompt {
    var hostID: String?
    var requestID: String?
    /// The computer the browser signs in to.
    var computer = ""
    /// It came up by itself; until someone has seen it, it may also leave by itself.
    var auto = false
    var seen = false
    var phase = SignInPhase.loading
    /// As it was shown: the answer sends back this code.
    var request: SignInRequest?
    var sending = false
    var error: String?
    /// Views older than this were read before the sheet asked again; nil while that is on its way.
    var since: UInt64?

    /// Choices, focus and taps belong to this one request.
    var key: String { signInKey(hostID ?? "", requestID ?? "") }
}

func signInKey(_ hostID: String, _ requestID: String) -> String { "\(hostID)/\(requestID)" }

extension SignInQuery {
    /// A later read of the same session has a higher one.
    var order: UInt64 { UInt64(revision) ?? 0 }
}

/// The prompt after its host's query. The request on screen never changes to another one.
func signInStep(_ prompt: SignInPrompt, _ query: SignInQuery) -> SignInPrompt {
    guard !prompt.phase.final, let since = prompt.since, query.order >= since, let view = query.data else { return prompt }
    var next = prompt
    let request = view.requests.first { $0.request_id == prompt.requestID }
    if view.state == "unsupported" {
        next.phase = .outdated; next.sending = false
    } else if view.state == "denied" {
        next.phase = .refused; next.sending = false
    } else if let request {
        next.phase = .ask
        // Never swap what is being compared: only the first copy of a request is shown and sent.
        if prompt.request == nil {
            next.request = request
            next.error = nil
            if !view.host.isEmpty { next.computer = view.host }
        }
    } else if prompt.sending {
        // Its own answer says how it went.
    } else if view.state == "ready" {
        next.phase = .gone
    } else if prompt.request != nil {
        // Reconnecting: what was shown stays.
    } else if view.state == "failed" {
        next.phase = .failed; next.error = view.error?.message
    } else {
        next.phase = .loading
    }
    return next
}

/// The oldest waiting request nobody was asked about yet. Only a freshly read list may prompt.
func nextSignIn(order: [String], hosts: [String: SignInQuery], asked: Set<String>) -> SignInPrompt? {
    for id in order {
        guard let view = hosts[id]?.data, view.available, view.state == "ready",
              let request = view.requests.first(where: { !asked.contains(signInKey(id, $0.request_id)) && !view.busy_ids.contains($0.request_id) })
        else { continue }
        return SignInPrompt(hostID: id, requestID: request.request_id, computer: view.host, auto: true,
                            phase: .ask, request: request, since: 0)
    }
    return nil
}

@MainActor @Observable
final class SignInModel {
    private(set) var hosts: [String: SignInQuery] = [:]
    private(set) var prompt: SignInPrompt?
    /// Someone closed the sheet and it is on its way out; the next one waits for that.
    private(set) var closing = false
    /// What that sheet showed, while it slides out.
    private(set) var leaving: SignInPrompt?
    /// What went wrong with removing a browser, by host id.
    private(set) var notices: [String: String] = [:]

    @ObservationIgnored private weak var catalog: HostsModel?
    @ObservationIgnored private let resolve: (SignInLinkRequest) -> SignInLink?
    /// Which session a host's view came from: a reopened one counts its revisions from the start.
    @ObservationIgnored private var stores: [String: ObjectIdentifier] = [:]
    /// Requests that had their sheet. They stay in Browser sign-in, but don't come up again.
    @ObservationIgnored private var asked: Set<String> = []
    @ObservationIgnored private var opening: Task<Void, Never>?

    private static let hostsWait: TimeInterval = 10
    private static let answerWait: TimeInterval = 60
    private static let notConnected = "Not connected. Nothing was changed."
    private static let unconfirmed = "Couldn't confirm that it worked. Look at the browser before you try again."

    init(hosts: HostsModel, resolve: @escaping (SignInLinkRequest) -> SignInLink? = resolveSignInLink) {
        catalog = hosts
        self.resolve = resolve
        hosts.onSignInChange = { [weak self] id in self?.hostChanged(id) }
        hosts.onSignInLink = { [weak self] link in self?.open(.link(link)) }
    }

    func view(_ hostID: String) -> SignInView? { hosts[hostID]?.data }

    /// A host's projection changed, or the host is gone.
    func hostChanged(_ id: String) {
        guard let session = catalog?.session(id), session.row?.auth_state == "paired" else {
            if hosts[id] != nil || stores[id] != nil { drop(id) }
            return
        }
        let store = ObjectIdentifier(session.store)
        if stores[id] != store {
            stores[id] = store
            hosts[id] = nil
            if prompt?.hostID == id, prompt?.since != nil { prompt?.since = 0 }
        }
        guard let data = session.store.snapshots["signin"], let query = try? JSONDecoder().decode(SignInQuery.self, from: data) else { return }
        apply(id, query)
    }

    private func apply(_ id: String, _ query: SignInQuery) {
        if let known = hosts[id], query.order <= known.order { return }
        hosts[id] = query
        if let shown = prompt, shown.hostID == id { prompt = signInStep(shown, query) }
        offer()
    }

    /// The pairing is gone, and with it what this phone knew.
    private func drop(_ id: String) {
        hosts[id] = nil
        stores[id] = nil
        notices[id] = nil
        if var shown = prompt, shown.hostID == id, !shown.phase.final {
            shown.phase = .notPaired
            shown.sending = false
            prompt = shown
        }
        offer()
    }

    /// Shows the next waiting request when the sheet is free.
    private func offer() {
        guard !closing else { return }
        // One that came and went while Verde was locked or in the background has nothing to tell.
        if let shown = prompt, !shown.auto || shown.seen || !shown.phase.final { return }
        let next = nextSignIn(order: catalog?.catalog.hosts.map(\.id) ?? [], hosts: hosts, asked: asked)
        if let next { asked.insert(next.key) }
        if next != nil || prompt != nil { prompt = next }
    }

    /// The sheet is in front of a person.
    func seen() { if prompt?.seen == false { prompt?.seen = true } }

    /// Someone asked to see a request: a link, a scanned code, a notification or a list row.
    func open(_ target: SignInOpen) {
        opening?.cancel()
        opening = Task {
            switch target {
            case .request(let host, let id): await openRequest(host, id)
            case .link(let link):
                show(SignInPrompt())
                // Right after a cold start the pairings are still being read.
                await wait { catalog in !catalog.loading && !catalog.rows.contains(where: Self.settling) }
                guard !Task.isCancelled, let catalog else { return }
                let paired = catalog.rows.filter { $0.view?.auth_state == "paired" }
                let found = resolve(SignInLinkRequest(link: link, hosts: paired.map { SignInLinkHost(host_id: $0.saved.id, runtime_id: $0.view?.runtime_id) }))
                guard found?.status == "ok", let host = found?.host_id, let id = found?.request_id else {
                    show(SignInPrompt(phase: found?.status == "unknown_host" ? .notPaired : .badLink))
                    return
                }
                await openRequest(host, id)
            }
        }
    }

    private func openRequest(_ id: String, _ requestID: String) async {
        // Already on screen: keep the choices made so far.
        if let shown = prompt, shown.hostID == id, shown.requestID == requestID, shown.request != nil, !shown.phase.final { return }
        let known = view(id)
        var next = SignInPrompt(hostID: id, requestID: requestID, computer: catalog?.row(id)?.saved.label ?? "")
        if let known, known.state == "ready", let request = known.requests.first(where: { $0.request_id == requestID }) {
            if !known.host.isEmpty { next.computer = known.host }
            next.phase = .ask
            next.request = request
            next.since = 0
            show(next)
            return
        }
        show(next)
        await wait { catalog in !catalog.loading && !catalog.rows.contains { $0.saved.id == id && Self.settling($0) } }
        guard !Task.isCancelled else { return }
        guard let row = catalog?.row(id), row.view == nil || row.view?.auth_state == "paired" else {
            next.phase = .notPaired
            show(next)
            return
        }
        guard let query = await refreshed(id) else {
            guard !Task.isCancelled else { return }
            next.phase = .failed
            show(next)
            return
        }
        guard !Task.isCancelled else { return }
        next.since = query.order
        show(next)
        // The view may have been published before this read came back.
        if let known = hosts[id], known.order >= query.order { prompt = signInStep(next, known) } else { apply(id, query) }
    }

    /// Asks the core to read the list again, and returns the view from after that.
    private func refreshed(_ id: String) async -> SignInQuery? {
        guard let session = catalog?.session(id) else { return nil }
        await session.start()
        guard let host = session.host else { return nil }
        do {
            try await host.send(.signin_refresh(EventSigninRefresh(now_ms: 0, wall_time_ms: 0, intent_id: UUID().uuidString)))
        } catch { return nil }
        return await read(host)
    }

    private func read(_ host: CoreHost) async -> SignInQuery? {
        guard let data = try? await host.query("signin") else { return nil }
        return try? JSONDecoder().decode(SignInQuery.self, from: data)
    }

    private func show(_ next: SignInPrompt) {
        if next.hostID != nil, next.requestID != nil { asked.insert(next.key) }
        prompt = next
    }

    func retry() {
        guard let hostID = prompt?.hostID, let requestID = prompt?.requestID else { return }
        open(.request(host: hostID, id: requestID))
    }

    /// Closing answers nothing: the request waits in Browser sign-in until its time is over.
    func dismiss() {
        guard prompt != nil else { return }
        opening?.cancel()
        leaving = prompt
        prompt = nil
        closing = true
    }

    /// The sheet has left the screen.
    func dismissed() {
        guard closing else { return }
        closing = false
        leaving = nil
        offer()
    }

    /// A person's tap on Allow or Deny under `requestID`. A tap that comes after the sheet moved on does nothing.
    func answer(_ requestID: String, allow: Bool, remember: Bool, preset: String) {
        guard var shown = prompt, let hostID = shown.hostID, let request = shown.request, request.request_id == requestID,
              shown.phase == .ask, !shown.sending else { return }
        shown.sending = true
        shown.error = nil
        prompt = shown
        let key = shown.key
        Task {
            let (phase, error) = await send(hostID, request, allow: allow, remember: remember, preset: preset)
            guard var next = prompt, next.key == key, next.sending else { return }
            next.sending = false
            next.error = error
            if let phase { next.phase = phase }
            // Without an answer the list decides whether the request still waits.
            prompt = phase == nil ? hosts[hostID].map { signInStep(next, $0) } ?? next : next
        }
    }

    private func send(_ hostID: String, _ request: SignInRequest, allow: Bool, remember: Bool, preset: String) async -> (SignInPhase?, String?) {
        guard let session = catalog?.session(hostID), let host = session.host else { return (nil, Self.notConnected) }
        let intent = UUID().uuidString
        do {
            try await host.send(.signin_decide(EventSigninDecide(now_ms: 0, wall_time_ms: 0, intent_id: intent, request_id: request.request_id,
                                                                 match_code: request.match_code, allow: allow, remember: remember, preset: preset)))
        } catch CoreBridgeError.rejected { return (nil, Self.notConnected) } catch { return (nil, Self.unconfirmed) }
        guard let done = await settled(session, intent) else { return (nil, Self.unconfirmed) }
        guard done.state == "succeeded" else { return (nil, done.error?.message ?? Self.unconfirmed) }
        guard let answer = await read(host)?.data?.answer, answer.intent_id == intent else { return (nil, Self.unconfirmed) }
        switch answer.outcome {
        case "allowed": return (.allowed, nil)
        case "denied": return (.denied, nil)
        case "gone": return (.gone, nil)
        default: return (nil, Self.unconfirmed)
        }
    }

    /// Signs one browser out, after its confirmation.
    func revoke(_ hostID: String, deviceID: String) {
        notices[hostID] = nil
        Task {
            guard let session = catalog?.session(hostID), let host = session.host else { notices[hostID] = Self.notConnected; return }
            let intent = UUID().uuidString
            do {
                try await host.send(.signin_revoke(EventSigninRevoke(now_ms: 0, wall_time_ms: 0, intent_id: intent, device_id: deviceID)))
            } catch CoreBridgeError.rejected { notices[hostID] = Self.notConnected; return } catch { notices[hostID] = Self.unconfirmed; return }
            let done = await settled(session, intent)
            if done?.state != "succeeded" { notices[hostID] = done?.error?.message ?? Self.unconfirmed }
        }
    }

    func refresh(_ hostID: String) { Task { _ = await refreshed(hostID) } }

    /// The core's receipt once it is settled.
    private func settled(_ session: PairingModel, _ intent: String) async -> CoreOperation? {
        let deadline = Date().addingTimeInterval(Self.answerWait)
        while Date() < deadline, !Task.isCancelled {
            if let item = session.store.operations?.data?.items.first(where: { $0.intent_id == intent }), item.state != "pending" { return item }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return nil
    }

    private func wait(_ ready: (HostsModel) -> Bool) async {
        let deadline = Date().addingTimeInterval(Self.hostsWait)
        while let catalog, !ready(catalog), Date() < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    nonisolated private static func settling(_ row: HostRow) -> Bool {
        !row.fatal && (row.view == nil || row.view?.auth_state == "loading")
    }
}

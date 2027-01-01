import Foundation

/*
 * What needs the user across every paired host: the one count behind each "Needs you" button and
 * badge, the inbox's rows, and the cue for a new question. Pure; `needsYouHosts` (NeedsYouInbox.swift)
 * reads the inputs from each host's own core. IDs repeat across machines, so everything here is keyed
 * by the machine's `runtime_id` as well. Nothing here is logged.
 */

/// How current one host's lists are.
enum NeedsYouReach: Equatable {
    case live
    /// The last read failed, or it is reconnecting: rows stay, answers wait.
    case stale
    case offline

    fileprivate var rank: Int { self == .live ? 2 : self == .stale ? 1 : 0 }
}

/// A chat waiting for the user, usually for an approval, as the host's own attention set has it.
struct NeedsYouApproval: Equatable {
    var workspaceID: String
    var threadID: String
    var title: String
    var workspaceLabel: String = ""
    /// A companion's own chat or one it started: already part of that companion's `needs_you`.
    var owned = false
}

/// A browser waiting for a person to approve sign-in on a host this device may approve for.
/// Carries no match code, address or login: those appear only in the dedicated sign-in sheet.
struct NeedsYouSignIn: Equatable {
    var requestID: String
    var browser: String
    var computer: String = ""
    var expiresAtMs: Int64
}

/// One paired host's input.
struct NeedsYouHost {
    /// The saved host's ID on this phone.
    var id: String
    var label: String
    /// The machine itself. Two pairings of one machine share it.
    var runtimeID: String
    var reach: NeedsYouReach = .live
    /// `chat.questions.v1`. An older host can't take answers from here.
    var structured = true
    var questions: [UserQuestionCard] = []
    var questionsLoaded = true
    var cards: [CompanionNeedsYouCard] = []
    var cardsLoaded = true
    var approvals: [NeedsYouApproval] = []
    /// Only from an older host: chats waiting for typed input there, no companion's among them.
    var waiting: [NeedsYouApproval] = []
    /// Waiting browser sign-in requests on a host where this device may approve.
    var signIns: [NeedsYouSignIn] = []
    /// The companions' own `needs_you + questions_open`, for before the lists arrive.
    var reported = 0
}

struct NeedsYouEntry: Identifiable {
    enum Content {
        /// A pending browser sign-in; tapping opens the human-only sign-in sheet.
        case signIn(NeedsYouSignIn)
        /// A tool approval on a companion's card, or anything a companion asks about itself (a routine, a workspace, its autonomy).
        case card(CompanionNeedsYouCard)
        /// A chat's approval that no card shows.
        case approval(NeedsYouApproval)
        case question(UserQuestionCard)
    }

    /// The saved host to act on.
    let host: String
    let hostLabel: String
    let runtimeID: String
    let reach: NeedsYouReach
    let content: Content

    var id: String {
        switch content {
        case .signIn(let req): return needsYouKey(runtimeID, "signin|" + req.requestID)
        case .card(let card): return needsYouKey(runtimeID, "card|" + card.cardKey)
        case .approval(let chat): return needsYouKey(runtimeID, "chat|" + chat.workspaceID + "|" + chat.threadID)
        case .question(let card): return needsYouKey(runtimeID, "question|" + card.id)
        }
    }
    var question: UserQuestionCard? { if case .question(let card) = content { return card }; return nil }
    /// A tool approval, rather than a request about a companion.
    var isToolApproval: Bool {
        switch content {
        case .signIn: return false
        case .card(let card): return card.cardKind == .approval
        case .approval: return true
        case .question: return false
        }
    }
    fileprivate var createdAt: Int64 {
        switch content {
        case .signIn(let req): return req.expiresAtMs
        case .card(let card): return card.created_at_ms
        case .approval: return 0
        case .question(let card): return card.createdAt ?? 0
        }
    }
}

/// `(runtime_id, id)` as one key.
func needsYouKey(_ runtimeID: String, _ id: String) -> String { runtimeID + "\u{1F}" + id }

/// A host whose waits can't be answered from here, only counted.
struct NeedsYouOnHost: Equatable, Identifiable {
    var host: String
    var label: String
    var count: Int
    /// The chat to open there, when one is known.
    var chat: NeedsYouApproval? = nil
    var id: String { host }
}

/// A host whose rows may be out of date.
struct NeedsYouUnreachable: Equatable, Identifiable {
    var host: String
    var label: String
    var reach: NeedsYouReach
    var id: String { host }
}

struct NeedsYouInbox {
    /// Pending browser sign-ins, soonest expiry first. Never part of companion decisions.
    var signIns: [NeedsYouEntry] = []
    /// Tool approvals, then requests about a companion; each oldest first.
    var approvals: [NeedsYouEntry] = []
    /// Oldest first. A question without a date goes last.
    var questions: [NeedsYouEntry] = []
    var onHost: [NeedsYouOnHost] = []
    var unreachable: [NeedsYouUnreachable] = []
    var total = 0
}

/// One entry per machine: of several pairings, the one that can be answered now, else the first.
func distinctNeedsYouHosts(_ hosts: [NeedsYouHost]) -> [NeedsYouHost] {
    var out: [NeedsYouHost] = []
    for host in hosts {
        guard let index = out.firstIndex(where: { $0.runtimeID == host.runtimeID }) else { out.append(host); continue }
        func rank(_ host: NeedsYouHost) -> Int { host.reach.rank * 4 + (host.questionsLoaded ? 2 : 0) + (host.cardsLoaded ? 1 : 0) }
        if rank(host) > rank(out[index]) { out[index] = host }
    }
    return out
}

private func oldestFirst(_ entries: [NeedsYouEntry]) -> [NeedsYouEntry] {
    func age(_ entry: NeedsYouEntry) -> Int64 { entry.createdAt > 0 ? entry.createdAt : .max }
    return entries.enumerated().sorted { a, b in
        let (x, y) = (age(a.element), age(b.element))
        return x == y ? a.offset < b.offset : x < y
    }.map(\.element)
}

/// The inbox and its count: the union of pending browser sign-ins, human questions, the companions'
/// visible cards and the chat approvals no card shows. Lists that hold different things add up; the
/// larger of two counts would hide one of them.
func needsYouInbox(_ rawHosts: [NeedsYouHost], nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> NeedsYouInbox {
    let hosts = distinctNeedsYouHosts(rawHosts)
    var inbox = NeedsYouInbox()
    var signIns: [NeedsYouEntry] = [], tools: [NeedsYouEntry] = [], requests: [NeedsYouEntry] = [], questions: [NeedsYouEntry] = []
    var seen = Set<String>()
    // A companion's card can be about a chat on another machine, which reports the same approval.
    var approvedChats = Set<String>(), approvedCalls = Set<String>()
    var listed: [String: Int] = [:]
    func entry(_ host: NeedsYouHost, _ content: NeedsYouEntry.Content) -> NeedsYouEntry {
        NeedsYouEntry(host: host.id, hostLabel: host.label, runtimeID: host.runtimeID, reach: host.reach, content: content)
    }

    for host in rawHosts where host.reach != .offline {
        for req in host.signIns where req.expiresAtMs > nowMs {
            let row = entry(host, .signIn(req))
            guard seen.insert(row.id).inserted else { continue }
            signIns.append(row)
            inbox.total += 1
        }
    }
    for host in hosts {
        for card in host.cards where card.visibleToHuman(structured: host.structured) {
            // Prose decisions of an older host are answered there.
            if card.cardKind == .decision { continue }
            if card.cardKind == .approval {
                let call = card.turn_id.isEmpty || card.call_id.isEmpty ? nil : card.turn_id + "\u{1F}" + card.call_id
                if let call, !approvedCalls.insert(call).inserted { continue }
                let machine = card.host.map(\.runtime_id).flatMap { $0.isEmpty ? nil : $0 } ?? host.runtimeID
                approvedChats.insert(needsYouKey(machine, card.thread_id))
            }
            let row = entry(host, .card(card))
            guard seen.insert(row.id).inserted else { continue }
            if row.isToolApproval { tools.append(row) } else { requests.append(row) }
            listed[host.runtimeID, default: 0] += 1
        }
    }
    for host in hosts {
        var unowned = 0
        for chat in host.approvals where !approvedChats.contains(needsYouKey(host.runtimeID, chat.threadID)) {
            let row = entry(host, .approval(chat))
            guard seen.insert(row.id).inserted else { continue }
            tools.append(row)
            listed[host.runtimeID, default: 0] += 1
            if !chat.owned { unowned += 1 }
        }
        if host.reach != .live { inbox.unreachable.append(NeedsYouUnreachable(host: host.id, label: host.label, reach: host.reach)) }

        guard host.structured else {
            let decisions = host.cards.filter { $0.cardKind == .decision }
            // Without the card list the companions' own count is all there is; approvals listed above are in it.
            let owned = (listed[host.runtimeID] ?? 0) - unowned
            let waiting = (host.cardsLoaded ? decisions.count : Swift.max(0, host.reported - owned)) + host.waiting.count
            let chat = decisions.first { !$0.thread_id.isEmpty }.map {
                NeedsYouApproval(workspaceID: $0.workspace_id, threadID: $0.thread_id, title: $0.title, owned: true)
            } ?? host.waiting.first
            if waiting > 0 { inbox.onHost.append(NeedsYouOnHost(host: host.id, label: host.label, count: waiting, chat: chat)) }
            inbox.total += (listed[host.runtimeID] ?? 0) + waiting
            continue
        }

        for card in host.questions where card.open {
            let row = entry(host, .question(card))
            guard seen.insert(row.id).inserted else { continue }
            questions.append(row)
            listed[host.runtimeID, default: 0] += 1
        }
        let shown = listed[host.runtimeID] ?? 0
        if host.questionsLoaded && host.cardsLoaded {
            inbox.total += shown
        } else {
            // One list is still missing: the host's own counts stand in, never below what is listed.
            let fallback = host.reported + unowned
            inbox.total += fallback > shown ? fallback : shown
        }
    }
    inbox.signIns = oldestFirst(signIns)
    inbox.approvals = oldestFirst(tools) + oldestFirst(requests)
    inbox.questions = oldestFirst(questions)
    return inbox
}

/// Every row of the inbox: browser sign-ins, approvals and requests first, then questions, oldest first.
func needsYouItems(_ hosts: [NeedsYouHost], nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> [NeedsYouEntry] {
    let inbox = needsYouInbox(hosts, nowMs: nowMs)
    return inbox.signIns + inbox.approvals + inbox.questions
}

/// The one number every "Needs you" button and badge shows.
func needsYouCount(_ hosts: [NeedsYouHost], nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> Int {
    needsYouInbox(hosts, nowMs: nowMs).total
}

func needsYouBadgeText(_ count: Int) -> String? { count > 0 ? (count > 99 ? "99+" : String(count)) : nil }

/// What VoiceOver reads for the button.
func needsYouButtonValue(_ count: Int) -> String { count > 0 ? "\(count) waiting" : "Nothing waiting" }

// MARK: - Cue for a new question

/// Which machines were read before and every question seen on them. Kept across reconnects, so a
/// question is announced once or never.
struct QuestionCueState: Equatable {
    var primed: Set<String> = []
    var seen: Set<String> = []
}

struct QuestionCue: Equatable {
    struct Item: Equatable {
        /// The inbox row's ID.
        let id: String
        let asker: String
        let title: String
    }
    var items: [Item]

    /// "Moss asks: Which map size?", or "3 new questions need you".
    var text: String {
        guard items.count == 1, let item = items.first else { return "\(items.count) new questions need you" }
        return item.asker + " asks: " + item.title
    }

    /// Adds newer questions to a cue still waiting, and drops the ones no longer open.
    static func merged(_ old: QuestionCue?, _ new: QuestionCue?, open: Set<String>) -> QuestionCue? {
        let kept = (old?.items ?? []).filter { open.contains($0.id) }
        let added = (new?.items ?? []).filter { item in !kept.contains { $0.id == item.id } }
        return kept.isEmpty && added.isEmpty ? nil : QuestionCue(items: kept + added)
    }
}

/// The questions to announce after a change. The first list from a machine only shows what was
/// already there. A question that stays silent (quiet, notifications off, already on screen) counts
/// as seen, so nothing announces it later.
func freshQuestionCue(_ state: inout QuestionCueState, hosts: [NeedsYouHost], enabled: Bool,
                      onScreen: (NeedsYouEntry) -> Bool) -> QuestionCue? {
    // A machine already read through one pairing stays primed when another one takes over.
    var next = state
    var fresh: [QuestionCue.Item] = []
    for host in distinctNeedsYouHosts(hosts) where host.structured && host.questionsLoaded && host.reach == .live {
        let first = next.primed.insert(host.runtimeID).inserted
        for card in host.questions where card.open {
            let row = NeedsYouEntry(host: host.id, hostLabel: host.label, runtimeID: host.runtimeID, reach: host.reach, content: .question(card))
            guard next.seen.insert(row.id).inserted, !first, enabled, card.quiet != true, !onScreen(row) else { continue }
            fresh.append(.init(id: row.id, asker: card.asker, title: card.heading))
        }
    }
    if next != state { state = next }
    return fresh.isEmpty ? nil : QuestionCue(items: fresh)
}

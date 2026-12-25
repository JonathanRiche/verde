import Foundation

/*
 * Approving by voice: a yes counts only for the request whose whole command was read out. The app
 * checks that itself, against what the voice said and what was played. A request that can't be read
 * out is approved in its chat. Same rules as the desktop (`live_voice/read_out.zig`) and Android.
 */

/// What to say about a request.
struct ApprovalOffer: Equatable {
    var say: String
    /// What has to be heard before a yes counts, one part per line. Nil: only a no.
    var required: String?
    /// The command, when it can be said.
    var command: String?
}

private let readOutLimit = 200
private let elsewhere = " Open the chat to approve it. I can deny it for you."

func approvalOffer(_ request: ChatApprovalRequest?) -> ApprovalOffer {
    guard let request else { return ApprovalOffer(say: "I can't see what this request would run." + elsewhere) }
    if !request.whole || request.text.isEmpty { return ApprovalOffer(say: "This request is incomplete." + elsewhere) }
    if request.kind != "command" { return ApprovalOffer(say: "This request has to be read in the chat." + elsewhere) }
    let required = ([request.text] + request.notes).joined(separator: "\n")
    if required.utf8.count > readOutLimit || request.text.utf8.contains(10) {
        return ApprovalOffer(say: "This request is too long to read out." + elsewhere)
    }
    // Letters of other scripts can sound like the usual ones.
    if !request.exact || !request.warnings.isEmpty || !required.utf8.allSatisfy({ $0 == 10 || ($0 >= 32 && $0 < 127) }) {
        return ApprovalOffer(say: "This request has characters I can't read out." + elsewhere)
    }
    var lines: [String] = ["\(request.speaker) wants to run: \(request.text)"]
    lines += request.notes
    if let says = request.says, says.utf8.count <= readOutLimit { lines.append("\(request.speaker) says: \(says)") }
    lines.append("Allow it?")
    return ApprovalOffer(say: lines.joined(separator: "\n"), required: required, command: request.text)
}

/// The request last spoken about, and how far that got. Times are seconds of one steady clock.
struct ApprovalReading {
    enum Answer: Equatable {
        /// Read out in full, and the person has spoken since.
        case counts
        /// Read out in full, but nobody has answered yet.
        case wait
        /// Not read out in full.
        case unread
        /// It can't be, so only a no counts.
        case never
    }
    private enum State { case reading, read, answered }
    /// After this many readings that weren't complete it is left to the chat.
    private static let tries = 2

    private(set) var chat = ""
    /// Names the request; nil when none was spoken about.
    private(set) var request: String?
    private var required: String?
    private var tries = 0
    private var state = State.reading
    private var heard = ""
    /// The current answer was cut off; what it still sends isn't played.
    private var cut = false
    /// All of it was said. It counts once its audio was played.
    private var complete = false
    private var playsUntil: TimeInterval = 0

    mutating func offer(chat: String, request: String, required: String?) {
        tries = self.request == request ? tries + 1 : 0
        self.chat = chat
        self.request = request
        self.required = tries < Self.tries ? required : nil
        state = .reading
        heard = ""
        cut = false
        complete = false
    }

    mutating func clear() {
        request = nil
        tries = 0
    }

    /// Words the voice speaks, as its provider writes them down.
    mutating func said(_ words: String) {
        if request != nil && !cut && !complete && heard.utf8.count < 4096 { heard += words }
    }

    /// 16-bit mono audio that was handed to the speaker.
    mutating func audio(bytes: Int, rate: Double, now: TimeInterval) {
        playsUntil = max(playsUntil, now) + Double(bytes) / 2 / rate
    }

    /// The voice starts another answer.
    mutating func began() {
        cut = false
        if !complete { heard = "" }
    }

    /// The answer's text has ended. Its audio may still be playing.
    mutating func ended() {
        cut = false
        if state == .reading, let required, heardAll(required, heard) { complete = true }
        heard = ""
    }

    /// The person started to speak; what was still to come was not played.
    mutating func interrupted(now: TimeInterval) {
        settle(now)
        if state == .read { state = .answered }
        heard = ""
        complete = false
        cut = true
        playsUntil = now
    }

    mutating func userSpoke(now: TimeInterval) {
        settle(now)
        if state == .read { state = .answered }
    }

    mutating func answer(now: TimeInterval) -> Answer {
        settle(now)
        guard request != nil, required != nil else { return .never }
        switch state {
        case .answered: return .counts
        case .read: return .wait
        case .reading: return .unread
        }
    }

    private mutating func settle(_ now: TimeInterval) {
        if state == .reading && complete && now >= playsUntil { state = .read }
    }
}

/// Every part of `required` was said. The first is the command, the others are notes of Verde's.
func heardAll(_ required: String, _ heard: String) -> Bool {
    required.components(separatedBy: "\n").enumerated().allSatisfy { index, part in readOut(part, heard, note: index > 0) }
}

/// `text` was read out with all its characters. A symbol counts when it stands in the transcript or
/// was called by its name. How a note is punctuated isn't spoken.
func readOut(_ text: String, _ heard: String, note: Bool = false) -> Bool {
    let text = Array(text.utf8), heard = Array(heard.utf8)
    for start in heard.indices where start == 0 || !isWord(heard[start - 1]) {
        if readFrom(text, heard, start, note) { return true }
    }
    return false
}

private func readFrom(_ text: [UInt8], _ heard: [UInt8], _ start: Int, _ note: Bool) -> Bool {
    var at = start
    for c in text {
        let stop = stops.contains(c)
        if c == 32 || (note && stop) { continue }
        while at < heard.count, spaces.contains(heard[at]) { at += 1 }
        // A transcript sets stops itself; inside a word they are the command's.
        if stop, at + 1 < heard.count, heard[at] == c, isWord(heard[at + 1]) {
            at += 1
            continue
        }
        while at < heard.count, spaces.contains(heard[at]) || stops.contains(heard[at]) { at += 1 }
        if at < heard.count, lowered(heard[at]) == lowered(c) {
            at += 1
            continue
        }
        guard let name = (symbolNames[c] ?? []).first(where: { name in
            let end = at + name.utf8.count
            return end <= heard.count && zip(name.utf8, heard[at..<end]).allSatisfy { $0 == lowered($1) }
                && (end == heard.count || !isWord(heard[end]))
        }) else { return false }
        at += name.utf8.count
    }
    return at == heard.count || !isWord(heard[at])
}

private let spaces = Set(" \n\r\t".utf8)
private let stops = Set(".,:;?!\"'`".utf8)

private func lowered(_ c: UInt8) -> UInt8 { c >= 65 && c <= 90 ? c + 32 : c }
private func isWord(_ c: UInt8) -> Bool { (c >= 48 && c <= 57) || (lowered(c) >= 97 && lowered(c) <= 122) }

private let symbolNames: [UInt8: [String]] = {
    let names: [Character: [String]] = [
        "-": ["dash", "hyphen", "minus"],
        "_": ["underscore"],
        "/": ["slash", "forward slash"],
        "\\": ["backslash"],
        ".": ["dot", "period", "point"],
        ",": ["comma"],
        ":": ["colon"],
        ";": ["semicolon"],
        "?": ["question mark"],
        "!": ["exclamation mark", "exclamation point"],
        "\"": ["double quote", "quote"],
        "'": ["single quote", "apostrophe"],
        "`": ["backtick"],
        "&": ["ampersand", "and"],
        "|": ["pipe"],
        ">": ["greater than"],
        "<": ["less than"],
        "=": ["equals", "equal sign"],
        "+": ["plus"],
        "*": ["star", "asterisk"],
        "$": ["dollar sign", "dollar"],
        "~": ["tilde"],
        "@": ["at"],
        "#": ["hash", "pound"],
        "%": ["percent"],
        "^": ["caret"],
        "(": ["open parenthesis", "open paren"],
        ")": ["close parenthesis", "close paren"],
        "[": ["open bracket"],
        "]": ["close bracket"],
        "{": ["open brace"],
        "}": ["close brace"],
    ]
    var out: [UInt8: [String]] = [:]
    for (symbol, spoken) in names { if let c = symbol.asciiValue { out[c] = spoken } }
    return out
}()

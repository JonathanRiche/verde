import Foundation

/// Desktop-parity per-frame exponential reveal smoother (`chat_controller.zig:72-103`),
/// fence-aware streaming Markdown splitter, and tail-follow key helper.
let streamRevealTauMs: Double = 140.0
let streamRevealMinCharsPerMs: Double = 0.09
let streamRevealMaxBacklog: Int = 4096

/// Advances `revealed` toward `total` for a display frame of `dtMs` milliseconds.
/// - Snaps immediately past `maxBacklog` so long catch-up bursts never lag behind.
/// - Starts visibly on the very first frame once `total > 0`.
/// - Smoothly eases multi-word bursts with an exponential time constant (`tauMs`)
///   plus a steady minimum cadence (`minCharsPerMs`, 90 chars/sec floor).
func streamRevealStep(
    revealed: Int,
    total: Int,
    dtMs: Double,
    tauMs: Double = streamRevealTauMs,
    minCharsPerMs: Double = streamRevealMinCharsPerMs,
    maxBacklog: Int = streamRevealMaxBacklog
) -> Int {
    guard total > 0 else { return 0 }
    if revealed >= total { return total }
    let backlog = total - revealed
    if backlog > maxBacklog { return total }
    let clampedDt = min(max(dtMs, 1.0), 64.0)
    if revealed <= 0 {
        let initial = Int(ceil(max(1.0, minCharsPerMs * clampedDt)))
        return min(total, initial)
    }
    let alpha = 1.0 - exp(-clampedDt / tauMs)
    let expStep = Double(backlog) * alpha
    let minStep = minCharsPerMs * clampedDt
    let advance = Int(ceil(max(1.0, max(expStep, minStep))))
    return min(total, revealed + advance)
}

/// Returns a prefix of `text` of at least `utf16Length` UTF-16 code units (clamped to `text`),
/// advancing to the nearest safe grapheme/UTF-16 boundary so surrogate pairs and emoji never split.
func utf16SafePrefix(_ text: String, utf16Length: Int) -> String {
    let total = text.utf16.count
    if utf16Length <= 0 { return "" }
    if utf16Length >= total { return text }
    let rawIndex = text.utf16.index(text.utf16.startIndex, offsetBy: utf16Length)
    if let exact = rawIndex.samePosition(in: text) {
        return String(text[..<exact])
    }
    // `rawIndex` landed inside a multi-unit Character (surrogate pair / combining sequence);
    // advance to the end of that Character so partial glyphs never appear.
    var cursor = rawIndex
    while cursor < text.utf16.endIndex {
        cursor = text.utf16.index(after: cursor)
        if let aligned = cursor.samePosition(in: text) {
            return String(text[..<aligned])
        }
    }
    return text
}

/// Splits streaming Markdown `text` into `(stable, tail)` at the last safe top-level blank line
/// (`\n\n`) outside fenced code blocks (` ``` ` / `~~~`). Settled paragraphs in `stable` hit the
/// LRU markdown cache at 100%, while only the short `tail` re-parses as new tokens arrive.
func splitStreamingMarkdown(_ text: String) -> (stable: String, tail: String) {
    guard !text.isEmpty else { return ("", "") }
    var fenceChar: Character?
    var fenceLen = 0
    var lastSplit: String.Index?
    var prevBlank = false
    var lineStart = text.startIndex
    while lineStart < text.endIndex {
        let lineEnd = text[lineStart...].firstIndex(of: "\n") ?? text.endIndex
        let line = text[lineStart..<lineEnd]
        let trimmed = line.drop(while: { $0 == " " || $0 == "\t" || $0 == ">" })
        if fenceChar == nil {
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                let ch = trimmed.first!
                fenceChar = ch
                // Only the run that opens the line: the text after it may hold the same character.
                fenceLen = trimmed.prefix(while: { $0 == ch }).count
                prevBlank = false
            } else if trimmed.isEmpty {
                if !prevBlank, lineEnd < text.endIndex {
                    let afterNewline = text.index(after: lineEnd)
                    if afterNewline < text.endIndex {
                        lastSplit = afterNewline
                    }
                }
                prevBlank = true
            } else {
                prevBlank = false
            }
        } else {
            let ch = fenceChar!
            if trimmed.first == ch {
                var count = 0
                var idx = trimmed.startIndex
                while idx < trimmed.endIndex, trimmed[idx] == ch {
                    count += 1
                    idx = trimmed.index(after: idx)
                }
                if count >= fenceLen && trimmed[idx...].allSatisfy({ $0 == " " || $0 == "\t" || $0 == "\r" }) {
                    fenceChar = nil
                    fenceLen = 0
                }
            }
            prevBlank = false
        }
        lineStart = lineEnd < text.endIndex ? text.index(after: lineEnd) : text.endIndex
    }
    guard let split = lastSplit, split > text.startIndex, split < text.endIndex else {
        return ("", text)
    }
    var stableEnd = split
    while stableEnd > text.startIndex {
        let prev = text.index(before: stableEnd)
        if text[prev] == "\n" { stableEnd = prev } else { break }
    }
    let stable = String(text[..<stableEnd])
    let tail = String(text[split...])
    if stable.isEmpty || tail.isEmpty { return ("", text) }
    return (stable, tail)
}

/// Tail growth key for auto-scroll following: tracks the trailing streaming message or think row
/// even when `.working` or `.approval` sits after it as the last list item.
func transcriptTailKey(_ items: [TranscriptItem]) -> String {
    var key = "\(items.count)|\(items.last?.id ?? "")"
    if case .working(let turn, let waiting) = items.last {
        key += "|\(turn.status)|\(waiting)"
    }
    for item in items.reversed() {
        switch item {
        case .message(let row):
            key += "|m:\(row.id):\(row.body.utf16.count):\(row.delivery)"
            return key
        case .think(let row):
            key += "|t:\(row.id):\(row.body.utf16.count):\(row.delivery)"
            return key
        case .crewExchange(_, let rows):
            key += "|x:\(rows.count):\(rows.last?.body.utf16.count ?? 0)"
            return key
        case .working, .approval:
            continue
        default:
            return key
        }
    }
    return key
}

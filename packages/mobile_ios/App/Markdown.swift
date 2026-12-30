import SwiftUI
import UIKit

/// Block model built from the core's K-11 markdown AST. There is deliberately no Swift markdown
/// parser: when the core cannot render a body (too large, query failure) the source is shown as text.
indirect enum MdBlock: Equatable {
    case paragraph(AttributedString)
    case heading(Int, AttributedString)
    case bullets(ordered: Bool, items: [[MdBlock]])
    case quote([MdBlock])
    case code(String, language: String?)
    case rule
    case table([[AttributedString]])

    var kindName: String {
        switch self {
        case .paragraph: return "Paragraph"
        case .heading: return "Heading"
        case .bullets: return "Bullets"
        case .quote: return "Quote"
        case .code: return "Code"
        case .rule: return "Rule"
        case .table: return "Table"
        }
    }
}

/// A finished render query; `value == nil` means "render the source text as-is".
struct RenderResult<T> {
    let value: T?
    init(_ value: T?) { self.value = value }
}

/// K-11 `highlight` queries for code blocks; the transcript (and later the I-09 file viewer) supply one.
@MainActor
protocol HighlightSource: AnyObject {
    func cachedHighlight(_ code: String, language: String) -> RenderResult<[RenderSpan]>?
    func highlight(_ code: String, language: String) async -> RenderResult<[RenderSpan]>
    func highlightStreaming(_ code: String, language: String) async -> RenderResult<[RenderSpan]>
}

extension HighlightSource {
    func highlightStreaming(_ code: String, language: String) async -> RenderResult<[RenderSpan]> {
        await highlight(code, language: language)
    }
}

/// Only the link schemes the core admits are ever made tappable.
func safeLinkUrl(_ url: String?) -> URL? {
    guard let value = url?.trimmingCharacters(in: .whitespacesAndNewlines), let colon = value.firstIndex(of: ":") else { return nil }
    guard ["http", "https", "mailto"].contains(value[..<colon].lowercased()) else { return nil }
    return URL(string: value)
}

func citationLabel(_ citation: FileCitation) -> String {
    var label = basename(citation.path)
    if let line = citation.line {
        label += ":\(line)"
        if let end = citation.end_line, end > line { label += "-\(end)" }
    }
    return label
}

/// File citations travel inside the attributed text as private `verde-citation:` links and are
/// routed back through the transcript's `OpenURLAction`; they are never opened by the system.
let citationScheme = "verde-citation"

func citationURL(_ citation: FileCitation) -> URL? {
    var components = URLComponents()
    components.scheme = citationScheme
    var items = [URLQueryItem(name: "path", value: citation.path)]
    if let line = citation.line { items.append(URLQueryItem(name: "line", value: String(line))) }
    if let end = citation.end_line { items.append(URLQueryItem(name: "end", value: String(end))) }
    components.queryItems = items
    return components.url
}

func citation(from url: URL) -> FileCitation? {
    guard url.scheme == citationScheme,
          let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
          let path = items.first(where: { $0.name == "path" })?.value else { return nil }
    func number(_ name: String) -> UInt64? { items.first { $0.name == name }?.value.flatMap(UInt64.init) }
    return FileCitation(path: path, line: number("line"), end_line: number("end"))
}

/// Non-shadowing alias for views that also hold a `citation` property (e.g. `FileViewer`).
func parseCitationURL(_ url: URL) -> FileCitation? { citation(from: url) }

/// `@`-mentions travel inside the attributed text as private `verde-mention:` links and are
/// routed back through the transcript's `OpenURLAction`; they are never opened by the system.
let mentionScheme = "verde-mention"

func mentionURL(_ ref: MentionRef) -> URL? {
    var components = URLComponents()
    components.scheme = mentionScheme
    components.host = ref.kind.rawValue
    var items: [URLQueryItem] = [
        URLQueryItem(name: "title", value: ref.title),
        URLQueryItem(name: "workspace_id", value: ref.workspace_id),
        URLQueryItem(name: "thread_id", value: ref.thread_id),
    ]
    if let companionID = ref.companion_id, !companionID.isEmpty {
        items.append(URLQueryItem(name: "companion_id", value: companionID))
    }
    if let host = ref.host, !host.isEmpty {
        items.append(URLQueryItem(name: "host", value: host))
    }
    components.queryItems = items
    return components.url
}

func mention(from url: URL) -> MentionRef? {
    guard url.scheme == mentionScheme,
          let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
          let items = components.queryItems else { return nil }
    func value(_ name: String) -> String? { items.first(where: { $0.name == name })?.value }
    let kindRaw = components.host ?? value("kind") ?? ""
    guard let kind = MentionRefKind(rawValue: kindRaw) else { return nil }
    let title = value("title") ?? ""
    let workspaceID = value("workspace_id") ?? ""
    let threadID = value("thread_id") ?? ""
    let companionID = value("companion_id").flatMap { $0.isEmpty ? nil : $0 }
    let host = value("host").flatMap { $0.isEmpty ? nil : $0 }
    switch kind {
    case .companion:
        guard companionID != nil || !threadID.isEmpty else { return nil }
    case .chat:
        guard !workspaceID.isEmpty, !threadID.isEmpty else { return nil }
    }
    return MentionRef(
        kind: kind,
        title: title,
        companion_id: companionID,
        workspace_id: workspaceID,
        thread_id: threadID,
        host: host
    )
}

func parseMentionURL(_ url: URL) -> MentionRef? { mention(from: url) }

// MARK: - AST → blocks

func markdownBlocks(_ nodes: [MarkdownNode]) -> [MdBlock] {
    var out: [MdBlock] = []
    for node in nodes { block(node, into: &out) }
    return out
}

private func block(_ node: MarkdownNode, into out: inout [MdBlock]) {
    switch node.kind {
    case "document": node.children.forEach { block($0, into: &out) }
    case "paragraph": out.append(.paragraph(inline(node.children)))
    case "heading": out.append(.heading(min(max(Int(node.level ?? 1), 1), 6), inline(node.children)))
    case "list":
        out.append(.bullets(ordered: node.ordered == true, items: node.children.map { item in
            var blocks: [MdBlock] = []
            if item.kind == "item" { item.children.forEach { block($0, into: &blocks) } } else { block(item, into: &blocks) }
            return blocks
        }))
    case "quote": out.append(.quote(markdownBlocks(node.children)))
    case "code_block":
        let language = node.language?.trimmingCharacters(in: .whitespaces)
        out.append(.code(node.text ?? "", language: language?.isEmpty == false ? node.language : nil))
    case "thematic_break": out.append(.rule)
    case "table":
        out.append(.table(node.children.filter { $0.kind == "table_row" }.map { row in row.children.map { inline($0.children) } }))
    default:
        // Inline content at block level (e.g. a bare image) becomes its own paragraph.
        out.append(.paragraph(inline([node])))
    }
}

private struct InlineStyle {
    var intent: InlinePresentationIntent = []
    var strike = false
    var underline = false
    var code = false
    var link: URL?
}

private typealias SwiftUIKeys = AttributeScopes.SwiftUIAttributes
private typealias FoundationKeys = AttributeScopes.FoundationAttributes

var inlineCodeBackground: Color { VerdeTheme.alternate }

/// Cached markdown keeps its content and links while code adopts the current palette.
func themedInline(_ source: AttributedString, background: Color) -> AttributedString {
    var result = source
    for run in source.runs where run[SwiftUIKeys.BackgroundColorAttribute.self] != nil {
        result[run.range][SwiftUIKeys.BackgroundColorAttribute.self] = background
    }
    return result
}

private func inline(_ nodes: [MarkdownNode]) -> AttributedString {
    var out = AttributedString()
    for node in nodes { appendInline(node, InlineStyle(), into: &out) }
    return out
}

private func appendInline(_ node: MarkdownNode, _ style: InlineStyle, into out: inout AttributedString) {
    func run(_ text: String, _ s: InlineStyle) {
        guard !text.isEmpty else { return }
        var c = AttributeContainer()
        if !s.intent.isEmpty { c[FoundationKeys.InlinePresentationIntentAttribute.self] = s.intent }
        if s.strike { c[SwiftUIKeys.StrikethroughStyleAttribute.self] = .single }
        if s.underline || s.link != nil { c[SwiftUIKeys.UnderlineStyleAttribute.self] = .single }
        if s.code { c[SwiftUIKeys.BackgroundColorAttribute.self] = inlineCodeBackground }
        if let link = s.link { c[FoundationKeys.LinkAttribute.self] = link }
        out.append(AttributedString(text, attributes: c))
    }
    func children(_ s: InlineStyle) { node.children.forEach { appendInline($0, s, into: &out) } }
    var s = style
    switch node.kind {
    case "text": run(node.text ?? "", style)
    case "emphasis": s.intent.insert(.emphasized); children(s)
    case "strong": s.intent.insert(.stronglyEmphasized); children(s)
    case "strike": s.strike = true; children(s)
    case "code":
        s.intent.insert(.code); s.code = true
        if let citation = node.citation, let url = citationURL(citation) { s.link = url }
        run(node.text ?? "", s)
    case "line_break": run("\n", style)
    case "link":
        if let mention = node.mention, let url = mentionURL(mention) {
            s.link = url
            s.intent.insert(.stronglyEmphasized)
            let label = node.text?.isEmpty == false ? node.text! : "@\(mention.title)"
            run(label, s)
        } else if let citation = node.citation, let url = citationURL(citation) {
            s.link = url
            if node.children.isEmpty { run(citationLabel(citation), s) } else { children(s) }
        } else if let url = safeLinkUrl(node.url) {
            s.link = url; children(s)
        } else {
            s.underline = true; children(s)
        }
    case "image":
        // Remote images are never fetched; the alt text stands in.
        s.intent.insert(.emphasized)
        run("[image", s)
        if !node.children.isEmpty { run(": ", s); children(s) }
        run("]", s)
    default: children(style)
    }
}

// MARK: - K-11 spans

/// Maps every UTF-8 byte offset of `text` to its UTF-16 index (continuation bytes map to the start
/// of their character), so K-11 byte spans can style a Swift string. Same table as Android's.
func utf8ToUtf16(_ text: String) -> [Int] {
    var out: [Int] = []
    out.reserveCapacity(text.utf8.count + 1)
    var index = 0
    for scalar in text.unicodeScalars {
        for _ in 0..<UTF8.width(scalar) { out.append(index) }
        index += UTF16.width(scalar)
    }
    out.append(index)
    return out
}

/// A styled range, in UTF-16 indices.
struct DiffRange: Equatable {
    let start: Int
    let end: Int
    let kind: String
}

/// K-11 byte spans mapped to UTF-16 ranges of `text` (clamped; empty ranges dropped).
func highlightRanges(_ text: String, _ spans: [RenderSpan]) -> [DiffRange] {
    if spans.isEmpty { return [] }
    let map = utf8ToUtf16(text)
    let last = UInt64(map.count - 1)
    return spans.compactMap { span in
        let start = map[Int(min(span.start, last))], end = map[Int(min(span.end, last))]
        return end > start ? DiffRange(start: start, end: end, kind: span.kind) : nil
    }
}

struct StyledRange {
    let start: Int
    let end: Int
    let attributes: AttributeContainer
}

/// Builds `text` with attribute ranges (UTF-16 indices on scalar boundaries). Overlaps merge in
/// range order. One sweep, so thousands of highlight spans stay linear.
func styledText(_ text: String, _ ranges: [StyledRange]) -> AttributedString {
    let units = Array(text.utf16)
    let count = units.count
    let valid = ranges.enumerated().compactMap { index, r -> (Int, Int, Int)? in
        let s = min(max(r.start, 0), count), e = min(max(r.end, 0), count)
        return e > s ? (index, s, e) : nil
    }
    if valid.isEmpty { return AttributedString(text) }
    var cuts = Set([0, count])
    for (_, s, e) in valid { cuts.insert(s); cuts.insert(e) }
    let sortedCuts = cuts.sorted()
    let byStart = valid.sorted { $0.1 < $1.1 }
    var next = 0
    var active: [(Int, Int, Int)] = []
    var out = AttributedString()
    for (a, b) in zip(sortedCuts, sortedCuts.dropFirst()) {
        active.removeAll { $0.2 <= a }
        while next < byStart.count && byStart[next].1 <= a { active.append(byStart[next]); next += 1 }
        let segment = String(decoding: units[a..<b], as: UTF16.self)
        if active.isEmpty { out.append(AttributedString(segment)); continue }
        var attributes = AttributeContainer()
        for (index, _, _) in active.sorted(by: { $0.0 < $1.0 }) { attributes = attributes.merging(ranges[index].attributes) }
        out.append(AttributedString(segment, attributes: attributes))
    }
    return out
}

/// The one syntax palette (S13), from theme tokens and the same as Android's: code blocks, tool
/// output, diffs and the file viewer all use it.
func tokenColor(_ kind: String) -> Color? {
    switch kind {
    case "keyword", "number", "constant_name": return VerdeTheme.heading1
    case "string": return VerdeTheme.diffAdd
    case "comment": return VerdeTheme.subtle
    case "type_name": return VerdeTheme.warning
    case "function_name": return VerdeTheme.accent
    case "property_name": return VerdeTheme.heading3
    case "operator", "punctuation": return VerdeTheme.muted
    default: return nil
    }
}

/// Syntax colours for K-11 token kinds (nil: unstyled).
func tokenAttributes(_ kind: String) -> AttributeContainer? {
    guard let value = tokenColor(kind) else { return nil }
    var c = AttributeContainer()
    c[SwiftUIKeys.ForegroundColorAttribute.self] = value
    if kind == "keyword" { c[FoundationKeys.InlinePresentationIntentAttribute.self] = .stronglyEmphasized }
    if kind == "comment" { c[FoundationKeys.InlinePresentationIntentAttribute.self] = .emphasized }
    return c
}

/// `code` coloured by the core's highlight spans.
func highlighted(_ code: String, _ spans: [RenderSpan]) -> AttributedString {
    styledText(code, highlightRanges(code, spans).compactMap { range in
        tokenAttributes(range.kind).map { StyledRange(start: range.start, end: range.end, attributes: $0) }
    })
}

// MARK: - Views

/// Rendered stable prefix paired with the exact prefix text it was parsed from.
struct RenderedStableMarkdown {
    let text: String
    let result: RenderResult<[MdBlock]>
}

/// Rendered streaming tail paired with the stable prefix and tail text it was parsed from.
struct RenderedTailMarkdown {
    let stablePrefix: String
    let text: String
    let result: RenderResult<[MdBlock]>
}

/// Complete rendered frame for a streaming message: settled prefix blocks plus active tail blocks.
struct StreamingMarkdownFrame: Equatable {
    let stable: [MdBlock]
    let tail: [MdBlock]

    var isEmpty: Bool { stable.isEmpty && tail.isEmpty }
    var allBlocks: [MdBlock] { stable + tail }
}

/// What `MarkdownText` renders while streaming.
enum StreamingMarkdownDisplay: Equatable {
    case rendered(stable: [MdBlock], tail: [MdBlock])
    case plain
}

/// Returns a complete `(stable, tail)` frame only when both halves match the current `split`.
/// A tail parsed under the same `split.stable` stays valid while the tail grows token-by-token.
func completeStreamingMarkdownFrame(
    split: (stable: String, tail: String),
    cachedStable: [MdBlock]?,
    cachedTail: [MdBlock]?,
    renderedStable: RenderedStableMarkdown?,
    renderedTail: RenderedTailMarkdown?
) -> StreamingMarkdownFrame? {
    let stableBlocks: [MdBlock]?
    if split.stable.isEmpty {
        stableBlocks = []
    } else if let cachedStable {
        stableBlocks = cachedStable
    } else if let renderedStable, renderedStable.text == split.stable {
        stableBlocks = renderedStable.result.value
    } else {
        stableBlocks = nil
    }

    let tailBlocks: [MdBlock]?
    if split.tail.isEmpty {
        tailBlocks = []
    } else if let cachedTail {
        tailBlocks = cachedTail
    } else if let renderedTail, renderedTail.stablePrefix == split.stable {
        tailBlocks = renderedTail.result.value
    } else {
        tailBlocks = nil
    }

    guard let sBlocks = stableBlocks, let tBlocks = tailBlocks else { return nil }
    return StreamingMarkdownFrame(stable: sBlocks, tail: tBlocks)
}

/// Resolves streaming display blocks:
/// - Renders the current `(stable, tail)` once both halves are ready for `split`.
/// - Falls back to plain text if the current `split`'s parse explicitly returned `nil` (e.g. oversized).
/// - Otherwise holds `lastComplete` so paragraph splits never hide or duplicate earlier paragraphs.
func resolveStreamingMarkdownDisplay(
    split: (stable: String, tail: String),
    cachedStable: [MdBlock]?,
    cachedTail: [MdBlock]?,
    renderedStable: RenderedStableMarkdown?,
    renderedTail: RenderedTailMarkdown?,
    lastComplete: StreamingMarkdownFrame?
) -> StreamingMarkdownDisplay {
    if let frame = completeStreamingMarkdownFrame(
        split: split,
        cachedStable: cachedStable,
        cachedTail: cachedTail,
        renderedStable: renderedStable,
        renderedTail: renderedTail
    ) {
        return .rendered(stable: frame.stable, tail: frame.tail)
    }
    let stableFailed = !split.stable.isEmpty && cachedStable == nil
        && renderedStable?.text == split.stable && renderedStable?.result.value == nil
    let tailFailed = !split.tail.isEmpty && cachedTail == nil
        && renderedTail?.stablePrefix == split.stable && renderedTail?.text == split.tail
        && renderedTail?.result.value == nil
    if stableFailed || tailFailed { return .plain }
    if let lastComplete, !lastComplete.isEmpty {
        return .rendered(stable: lastComplete.stable, tail: lastComplete.tail)
    }
    return .plain
}

/// Pending tail or settled markdown render request; carries its own `isStreaming` mode so a
/// settled render queued behind an in-flight streaming render runs non-streaming and caches.
struct TailRenderRequest: Equatable {
    let body: String
    let isStreaming: Bool
    let stablePrefix: String
}

/// Serializes tail markdown renders, coalescing intermediate updates while preserving each request's
/// `isStreaming` mode.
@MainActor
final class MarkdownTailScheduler {
    private struct Pending {
        let request: TailRenderRequest
        let render: @MainActor (TailRenderRequest) async -> RenderResult<[MdBlock]>
        let deliver: @MainActor (TailRenderRequest, RenderResult<[MdBlock]>) -> Void
    }

    private var pending: Pending?
    private var rendering: Task<Void, Never>?

    func schedule(
        _ request: TailRenderRequest,
        render: @escaping @MainActor (TailRenderRequest) async -> RenderResult<[MdBlock]>,
        deliver: @escaping @MainActor (TailRenderRequest, RenderResult<[MdBlock]>) -> Void
    ) {
        pending = Pending(request: request, render: render, deliver: deliver)
        guard rendering == nil else { return }
        rendering = Task { @MainActor [weak self] in
            while let self, let next = self.pending, !Task.isCancelled {
                self.pending = nil
                let decoded = await next.render(next.request)
                guard !Task.isCancelled else { return }
                next.deliver(next.request, decoded)
            }
            self?.rendering = nil
        }
    }

    func clearPending() {
        pending = nil
    }

    func cancel() {
        rendering?.cancel()
        rendering = nil
        pending = nil
    }

    /// Waits for the active render loop to finish (for deterministic tests).
    func waitForIdle() async {
        await rendering?.value
    }
}

/// Renders `text` from the core's markdown AST, falling back to the literal source.
struct MarkdownText: View {
    let text: String
    let model: TranscriptModel
    var streaming: Bool = false
    /// Shows cited images and videos under the settled text.
    var previews = false
    @Environment(\.compactChat) private var compact
    @Environment(\.chatFindHighlight) private var findHighlight
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var settledResult: RenderResult<[MdBlock]>?
    @State private var renderedTail: RenderedTailMarkdown?
    @State private var renderedStable: RenderedStableMarkdown?
    @State private var lastComplete: StreamingMarkdownFrame?
    @State private var tailScheduler = MarkdownTailScheduler()
    @State private var stableRequested: String?
    @State private var stableRendering: Task<Void, Never>?
    @State private var revealedLen: Int = -1
    @State private var revealTask: Task<Void, Never>?
    @State private var latestText: String = ""
    @State private var latestStreaming: Bool = false

    private var instantReveal: Bool {
        !streaming || reduceMotion || AppearanceSettings.shared.reducedMotion
    }

    private func instantRevealFor(_ isStreaming: Bool) -> Bool {
        !isStreaming || reduceMotion || AppearanceSettings.shared.reducedMotion
    }

    private var visibleText: String {
        visibleTextFor(text, isStreaming: streaming, revealed: revealedLen)
    }

    private func visibleTextFor(_ source: String, isStreaming: Bool, revealed: Int) -> String {
        if instantRevealFor(isStreaming) { return source }
        let total = source.utf16.count
        let effective = revealed < 0 || revealed >= total ? total : revealed
        return utf16SafePrefix(source, utf16Length: effective)
    }

    var body: some View {
        let _ = RenderProbe.hit("MarkdownText")
        Group {
            if !streaming {
                // A newer body keeps showing the previous render until its own arrives (no plain flash
                // while streaming); a cached render is used at once.
                let current = model.cachedMarkdown(text) ?? settledResult
                let blocks: [MdBlock]? = current?.value ?? (current == nil ? lastComplete?.allBlocks : nil)
                if let blocks {
                    let media = previews ? mediaCitations(blocks) : []
                    if media.isEmpty {
                        MarkdownBlocks(blocks: blocks, source: model).accessibilityIdentifier("markdown")
                    } else {
                        VStack(alignment: .leading, spacing: 0) {
                            MarkdownBlocks(blocks: blocks, source: model).accessibilityIdentifier("markdown")
                            MediaPreviewStrip(citations: media, text: text, model: model)
                        }
                    }
                } else {
                    // Pending (first frame) or unrenderable: the source text, never re-parsed in Swift.
                    Text(findHighlight?.apply(AttributedString(text)) ?? AttributedString(text)).font(VerdeTheme.ui(compact ? 14 : 15)).textSelection(.enabled).accessibilityIdentifier("plain-text")
                }
            } else {
                streamingContent
            }
        }
        .onAppear {
            latestText = text
            latestStreaming = streaming
            revealedLen = text.utf16.count
            syncRevealAndRender()
        }
        .onChange(of: text) { _, next in
            latestText = next
            syncRevealAndRender()
        }
        .onChange(of: streaming) { _, next in
            latestStreaming = next
            syncRevealAndRender()
        }
        .onDisappear { cancelTasks() }
    }

    @ViewBuilder
    private var streamingContent: some View {
        let visible = visibleText
        let split = splitStreamingMarkdown(visible)
        let cachedStable = split.stable.isEmpty ? nil : model.cachedMarkdown(split.stable)?.value
        let cachedTail = split.tail.isEmpty ? nil : model.cachedMarkdown(split.tail)?.value

        switch resolveStreamingMarkdownDisplay(
            split: split,
            cachedStable: cachedStable,
            cachedTail: cachedTail,
            renderedStable: renderedStable,
            renderedTail: renderedTail,
            lastComplete: lastComplete
        ) {
        case .rendered(let sBlocks, let tBlocks):
            VStack(alignment: .leading, spacing: 6) {
                if !sBlocks.isEmpty {
                    MarkdownBlocks(blocks: sBlocks, source: model, streaming: false)
                }
                if !tBlocks.isEmpty {
                    MarkdownBlocks(blocks: tBlocks, source: model, streaming: true)
                        .environment(\.chatFindHighlight, findHighlight?.after(markdownPlainText(sBlocks)))
                }
            }
            .accessibilityIdentifier("markdown")
        case .plain:
            Text(findHighlight?.apply(AttributedString(visible)) ?? AttributedString(visible)).font(VerdeTheme.ui(compact ? 14 : 15)).textSelection(.enabled).accessibilityIdentifier("plain-text")
        }
    }

    private func cancelTasks() {
        revealTask?.cancel(); revealTask = nil
        tailScheduler.cancel()
        stableRendering?.cancel(); stableRendering = nil; stableRequested = nil
    }

    private func syncRevealAndRender() {
        let currentText = latestText
        let isStreaming = latestStreaming
        let total = currentText.utf16.count
        if instantRevealFor(isStreaming) || revealedLen < 0 || revealedLen > total {
            revealTask?.cancel(); revealTask = nil
            revealedLen = total
        } else if revealedLen < total, revealTask == nil {
            startRevealLoop()
        }
        scheduleVisible(currentText, isStreaming: isStreaming, revealed: revealedLen)
    }

    private func startRevealLoop() {
        revealTask?.cancel()
        revealTask = Task { @MainActor in
            var lastTick = ProcessInfo.processInfo.systemUptime
            while !Task.isCancelled {
                let current = latestText
                let isStreaming = latestStreaming
                let target = current.utf16.count
                if instantRevealFor(isStreaming) || revealedLen >= target {
                    revealedLen = target
                    scheduleVisible(current, isStreaming: isStreaming, revealed: revealedLen)
                    break
                }
                try? await Task.sleep(for: .milliseconds(16))
                guard !Task.isCancelled else { break }
                let now = ProcessInfo.processInfo.systemUptime
                let dtMs = (now - lastTick) * 1000.0
                lastTick = now
                let newest = latestText
                let newestStreaming = latestStreaming
                let latestTarget = newest.utf16.count
                if instantRevealFor(newestStreaming) || revealedLen > latestTarget {
                    revealedLen = latestTarget
                } else {
                    revealedLen = streamRevealStep(revealed: revealedLen, total: latestTarget, dtMs: dtMs)
                }
                scheduleVisible(newest, isStreaming: newestStreaming, revealed: revealedLen)
                if revealedLen >= latestTarget { break }
            }
            revealTask = nil
        }
    }

    private func scheduleVisible(_ source: String, isStreaming: Bool, revealed: Int) {
        if !isStreaming {
            stableRequested = nil
            scheduleTail(source, isStreaming: false, stablePrefix: "")
            return
        }
        let split = splitStreamingMarkdown(visibleTextFor(source, isStreaming: true, revealed: revealed))
        if !split.stable.isEmpty {
            scheduleStable(split.stable)
        } else {
            stableRequested = nil
        }
        if !split.tail.isEmpty {
            scheduleTail(split.tail, isStreaming: true, stablePrefix: split.stable)
        } else {
            tailScheduler.clearPending()
        }
        updateLastComplete()
    }

    private func updateLastComplete() {
        guard latestStreaming else { return }
        let split = splitStreamingMarkdown(visibleTextFor(latestText, isStreaming: true, revealed: revealedLen))
        let cachedStable = split.stable.isEmpty ? nil : model.cachedMarkdown(split.stable)?.value
        let cachedTail = split.tail.isEmpty ? nil : model.cachedMarkdown(split.tail)?.value
        if let frame = completeStreamingMarkdownFrame(
            split: split,
            cachedStable: cachedStable,
            cachedTail: cachedTail,
            renderedStable: renderedStable,
            renderedTail: renderedTail
        ) {
            lastComplete = frame
        }
    }

    private func scheduleStable(_ prefix: String) {
        if let cached = model.cachedMarkdown(prefix) {
            renderedStable = RenderedStableMarkdown(text: prefix, result: cached)
            stableRequested = nil
            updateLastComplete()
            return
        }
        stableRequested = prefix
        guard stableRendering == nil else { return }
        stableRendering = Task { @MainActor in
            while let next = stableRequested, !Task.isCancelled {
                stableRequested = nil
                let decoded = await model.markdown(next)
                guard !Task.isCancelled else { return }
                renderedStable = RenderedStableMarkdown(text: next, result: decoded)
                updateLastComplete()
            }
            stableRendering = nil
        }
    }

    private func scheduleTail(_ body: String, isStreaming: Bool, stablePrefix: String) {
        if !isStreaming, let cached = model.cachedMarkdown(body) {
            settledResult = cached
            tailScheduler.clearPending()
            return
        }
        let request = TailRenderRequest(body: body, isStreaming: isStreaming, stablePrefix: stablePrefix)
        tailScheduler.schedule(
            request,
            render: { next in
                next.isStreaming ? await model.markdownStreaming(next.body) : await model.markdown(next.body)
            },
            deliver: { next, decoded in
                if next.isStreaming {
                    renderedTail = RenderedTailMarkdown(stablePrefix: next.stablePrefix, text: next.body, result: decoded)
                    updateLastComplete()
                } else {
                    settledResult = decoded
                }
            }
        )
    }
}

struct MarkdownBlocks: View {
    let blocks: [MdBlock]
    let source: HighlightSource
    var streaming: Bool = false
    @Environment(\.chatFindHighlight) private var findHighlight

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            let highlights = findHighlights(blocks, starting: findHighlight) { [$0] }
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                MdBlockView(block: block, source: source, streaming: streaming)
                    .environment(\.chatFindHighlight, highlights[index])
            }
        }
    }
}

private struct MdBlockView: View {
    let block: MdBlock
    let source: HighlightSource
    var streaming: Bool = false
    @Environment(\.compactChat) private var compact
    @Environment(\.chatFindHighlight) private var findHighlight

    private func styled(_ text: AttributedString) -> AttributedString {
        let themed = themedInline(text, background: VerdeTheme.alternate)
        return findHighlight?.apply(themed) ?? themed
    }

    var body: some View {
        switch block {
        case .paragraph(let text):
            Text(styled(text)) .font(VerdeTheme.ui(compact ? 14 : 15)).frame(maxWidth: .infinity, alignment: .leading)
        case .heading(let level, let text):
            Text(styled(text)).font(VerdeTheme.ui(compact ? (level == 1 ? 18 : level == 2 ? 16 : 15) : (level == 1 ? 24 : level == 2 ? 20 : 17), bold: true)).foregroundStyle(VerdeTheme.text)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityAddTraits(.isHeader)
        case .bullets(let ordered, let items):
            VStack(alignment: .leading, spacing: 4) {
                let highlights = findHighlights(items, starting: findHighlight) { $0 }
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(ordered ? "\(index + 1)." : "•") .font(VerdeTheme.ui(compact ? 14 : 15)).frame(minWidth: 20, alignment: .leading)
                        MarkdownBlocks(blocks: item, source: source, streaming: streaming)
                            .environment(\.chatFindHighlight, highlights[index])
                    }
                }
            }
        case .quote(let blocks):
            HStack(alignment: .top, spacing: 8) {
                RoundedRectangle(cornerRadius: 1.5).fill(VerdeTheme.border).frame(width: 3)
                MarkdownBlocks(blocks: blocks, source: source, streaming: streaming)
            }
            .fixedSize(horizontal: false, vertical: true)
        case .code(let code, let language):
            CodeBlock(code: code, language: language, source: source, streaming: streaming)
        case .rule:
            Divider()
        case .table(let rows):
            MarkdownTable(rows: rows)
        }
    }
}

/// Columns sized to their longest cell (capped, then wrapping), scrolling sideways in a rounded
/// well with an edge fade, so no cell is cut off.
private struct MarkdownTable: View {
    let rows: [[AttributedString]]
    @Environment(\.chatFindHighlight) private var findHighlight
    /// Roughly one footnote character, scaled with Dynamic Type.
    @ScaledMetric(relativeTo: .footnote) private var charWidth: CGFloat = 7.4
    @ScaledMetric(relativeTo: .footnote) private var maxColumn: CGFloat = 240

    private func width(_ column: Int) -> CGFloat {
        let longest = rows.map { $0.indices.contains(column) ? $0[column].characters.count : 0 }.max() ?? 0
        return min(maxColumn, max(48, CGFloat(longest) * charWidth)) + 20
    }

    var body: some View {
        let columns = rows.map(\.count).max() ?? 0
        let widths = (0..<columns).map(width)
        OverflowScroll(moreLabel: "More columns") {
            VStack(alignment: .leading, spacing: 0) {
                let highlights = findHighlights(rows, starting: findHighlight) { [.table([$0])] }
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    MarkdownTableRow(cells: row, widths: widths, header: index == 0)
                        .environment(\.chatFindHighlight, highlights[index])
                    if index < rows.count - 1 { Divider().overlay(VerdeTheme.border) }
                }
            }
        }
        .background(VerdeTheme.alternate.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(VerdeTheme.border))
        .accessibilityIdentifier("markdown-table")
    }
}

private struct MarkdownTableRow: View {
    let cells: [AttributedString]
    let widths: [CGFloat]
    let header: Bool
    @Environment(\.chatFindHighlight) private var findHighlight

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            let highlights = findHighlights(cells, starting: findHighlight) { [.paragraph($0)] }
            ForEach(Array(cells.enumerated()), id: \.offset) { column, cell in
                let themed = themedInline(cell, background: VerdeTheme.alternate)
                Text(highlights[column]?.apply(themed) ?? themed)
                    .font(header ? .footnote.weight(.semibold) : .footnote)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .frame(width: column < widths.count ? widths[column] : 120, alignment: .leading)
            }
        }
    }
}

/// Which edges hide more content. Only these two flags are state: a fractional offset from a
/// lazy re-layout can't change them, so scroll geometry never feeds back into layout.
struct OverflowEdges: Equatable {
    var leading = false
    var trailing = false
}

func overflowEdges(offset: CGFloat, content: CGFloat, container: CGFloat) -> OverflowEdges {
    guard container > 0 else { return OverflowEdges() }
    return OverflowEdges(leading: offset > 2, trailing: content - offset - container > 2)
}

/// Sideways-scrolling content with a fade on each edge that hides more of it (S3).
struct OverflowScroll<Content: View>: View {
    /// Shown as a small chevron badge on the trailing edge while more is off screen (tables).
    var moreLabel: String? = nil
    @ViewBuilder let content: () -> Content
    @State private var edges = OverflowEdges()

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: 0) {
                    Color.clear.frame(width: 1, height: 1).id(overflowStartID)
                    content()
                    Color.clear.frame(width: 1, height: 1).id(overflowEndID)
                }
            }
            .modifier(OverflowTracker(edges: $edges))
            .mask(OverflowFade(leading: edges.leading, trailing: edges.trailing))
            // S27: Android's link under the table, never a disc over its cells: "More columns ›"
            // while columns are hidden to the right, "‹ First columns" once scrolled to the end.
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if moreLabel != nil, edges.trailing || edges.leading {
                    OverflowLink(more: edges.trailing) {
                        withAnimation { proxy.scrollTo(edges.trailing ? overflowEndID : overflowStartID, anchor: edges.trailing ? .trailing : .leading) }
                    }
                }
            }
        }
    }
}

/// iOS 18 reads the horizontal scroll geometry; iOS 17 shows no fades.
private struct OverflowTracker: ViewModifier {
    @Binding var edges: OverflowEdges

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.onScrollGeometryChange(for: OverflowEdges.self) { g in
                overflowEdges(offset: g.contentOffset.x + g.contentInsets.leading, content: g.contentSize.width, container: g.containerSize.width)
            } action: { _, next in
                if next != edges { edges = next }
            }
        } else {
            content
        }
    }
}

private struct OverflowFade: View {
    let leading: Bool
    let trailing: Bool

    var body: some View {
        HStack(spacing: 0) {
            LinearGradient(colors: [Color.black.opacity(leading ? 0 : 1), Color.black], startPoint: .leading, endPoint: .trailing)
                .frame(width: 24)
            Rectangle().fill(Color.black)
            LinearGradient(colors: [Color.black, Color.black.opacity(trailing ? 0 : 1)], startPoint: .leading, endPoint: .trailing)
                .frame(width: 24)
        }
    }
}

/// "More columns": a chevron on the faded edge that says the content scrolls on.
private let overflowEndID = "overflow-end"
private let overflowStartID = "overflow-start"

/// The table's column link under it (44 points tall, accent text), as on Android.
private struct OverflowLink: View {
    let more: Bool
    let action: () -> Void

    var body: some View {
        HStack {
            Spacer(minLength: 0)
            Button(action: action) {
                Text(more ? "More columns ›" : "‹ First columns")
                    .font(VerdeTheme.ui(13, bold: true)).foregroundStyle(VerdeTheme.accent)
                    .padding(.horizontal, 10).frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(more ? "More columns" : "First columns")
            .accessibilityHint(more ? "Scrolls the table to its last columns." : "Scrolls the table back to its first columns.")
        }
    }
}

struct CodeBlock: View {
    let code: String
    let language: String?
    let source: HighlightSource
    var streaming: Bool = false
    @Environment(\.chatFindHighlight) private var findHighlight
    @State private var spans: RenderResult<[RenderSpan]>?

    private var key: String { (language ?? "") + "\u{0}" + (streaming ? "1" : "0") + "\u{0}" + code }

    var body: some View {
        let current = language.flatMap { source.cachedHighlight(code, language: $0) } ?? spans
        // Spans index the exact code the core highlighted; only the trailing newline is dropped for display.
        var text = highlighted(code, current?.value ?? [])
        if code.hasSuffix("\n"), let last = text.characters.indices.last { text.removeSubrange(last...) }
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language ?? "code") .font(VerdeTheme.ui(11)).foregroundStyle(VerdeTheme.muted)
                Spacer()
                CopyIconButton(label: "Copy code") { code.hasSuffix("\n") ? String(code.dropLast()) : code }
            }
            .padding(.leading, 10)
            OverflowScroll {
                Text(findHighlight?.apply(text) ?? text).font(VerdeTheme.mono()).fixedSize()
                    .padding(.horizontal, 10).padding(.bottom, 10)
                    .textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VerdeTheme.alternate.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(VerdeTheme.border))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityIdentifier("code-block")
        .task(id: key) {
            guard let language else { return }
            if streaming {
                if spans != nil { try? await Task.sleep(for: .milliseconds(120)) }
                guard !Task.isCancelled else { return }
                spans = await source.highlightStreaming(code, language: language)
            } else {
                spans = await source.highlight(code, language: language)
            }
        }
    }
}

// MARK: - Plain text

/// Rendered blocks as plain text (no markdown syntax): what Select text and Copy text show.
func markdownPlainText(_ blocks: [MdBlock]) -> String {
    blocks.map(plainBlock).filter { !$0.isEmpty }.joined(separator: "\n\n")
}

private func plainBlock(_ block: MdBlock) -> String {
    switch block {
    case .paragraph(let text), .heading(_, let text): return String(text.characters)
    case .bullets(let ordered, let items):
        return items.enumerated().map { index, item in
            (ordered ? "\(index + 1). " : "• ") + markdownPlainText(item).replacingOccurrences(of: "\n\n", with: "\n")
        }.joined(separator: "\n")
    case .quote(let blocks): return markdownPlainText(blocks)
    case .code(let code, _): return code.hasSuffix("\n") ? String(code.dropLast()) : code
    case .rule: return ""
    case .table(let rows): return rows.map { $0.map { String($0.characters) }.joined(separator: "\t") }.joined(separator: "\n")
    }
}

/// A sheet with a message's rendered text, freely selectable, plus Copy all.
struct SelectTextSheet: View {
    let text: String
    /// Reply: quotes the selected passage (the edit menu's Reply, before Copy); nil hides it.
    var reply: ((String) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            SelectableText(text: text, reply: reply.map { reply in { quote in reply(quote); dismiss() } })
                .background(VerdeTheme.background)
                .navigationTitle("Select text")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { BarButton("Done", bold: true) { dismiss() } }
                    ToolbarItem(placement: .primaryAction) { BarButton("Copy all") { UIPasteboard.general.string = text } }
                }
        }
        .presentationDetents([.medium, .large])
    }
}

/// Read-only, selectable text (drag handles, Copy, Select All) in the app's body font.
private struct SelectableText: UIViewRepresentable {
    let text: String
    var reply: ((String) -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.delegate = context.coordinator
        view.isEditable = false
        view.isSelectable = true
        view.backgroundColor = .clear
        view.adjustsFontForContentSizeCategory = true
        view.font = UIFontMetrics(forTextStyle: .body).scaledFont(for: UIFont(name: "NotoSans-Regular", size: 16) ?? .systemFont(ofSize: 16))
        view.textColor = UIColor(VerdeTheme.text)
        view.tintColor = UIColor(VerdeTheme.accent)
        view.textContainerInset = UIEdgeInsets(top: 16, left: 12, bottom: 16, right: 12)
        view.accessibilityIdentifier = "select-text"
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.reply = reply
        if view.text != text { view.text = text }
    }

    /// Adds Reply ahead of the system's own items (Copy, Select All, …), which stay as they are.
    final class Coordinator: NSObject, UITextViewDelegate {
        var reply: ((String) -> Void)?

        func textView(_ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
            guard let reply, let quote = selectedQuote(textView.text, range: range) else { return nil }
            let action = UIAction(title: "Reply", image: UIImage(systemName: "arrowshape.turn.up.left")) { _ in reply(quote) }
            return UIMenu(children: [action] + suggestedActions)
        }
    }
}

/// The selected passage to quote, trimmed; nil when the selection is empty or blank.
func selectedQuote(_ text: String, range: NSRange) -> String? {
    guard range.length > 0, let bounds = Range(range, in: text) else { return nil }
    let quote = text[bounds].trimmingCharacters(in: .whitespacesAndNewlines)
    return quote.isEmpty ? nil : quote
}


private func findHighlights<T>(_ parts: [T], starting: ChatFindHighlight?, blocks: (T) -> [MdBlock]) -> [ChatFindHighlight?] {
    var next = starting
    return parts.map { part in
        let previous = next
        if let previous, previous.preceding < previous.scanLimit {
            next = previous.after(markdownPlainText(blocks(part)))
        }
        return previous
    }
}

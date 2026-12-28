import SwiftUI
import PDFKit
import ImageIO
import Observation
import WebKit
import AVFoundation
import AVKit

/// Failure code from the core's file operation (`LocalError.code`), mapped to text by callers.
struct FileFetchFailure: Error { let code: String? }

/// Title/detail wording mirrors Android's `problemText`.
struct FileProblem: LocalizedError, Equatable {
    let title: String
    let detail: String
    /// Offers Retry whatever the title (skills word their own problems).
    var retry = false
    var errorDescription: String? { detail }
    static func sizeLabel(_ bytes: UInt32) -> String { bytes >= 1024 * 1024 ? "\(bytes / (1024 * 1024)) MB" : "\(bytes / 1024) KB" }
    static func of(_ code: String?, limit: UInt32) -> FileProblem {
        switch code {
        case "offline": return FileProblem(title: "Can't reach the host", detail: "Check your connection and try again.")
        case "connecting": return FileProblem(title: "Connecting to the host", detail: "Wait for the connection, then try again.")
        case "timeout": return FileProblem(title: "Host took too long", detail: "Try again. If this keeps happening, check the host's connection.")
        case "cancelled": return FileProblem(title: "Loading interrupted", detail: "Return to verde and try again.")
        case "busy": return FileProblem(title: "Too many files loading", detail: "Wait for the other files to finish, then try again.")
        case "server_unavailable": return FileProblem(title: "Host couldn't serve the file", detail: "Try again. If this keeps happening, check verde on the host.")
        case "identity": return FileProblem(title: "Host identity not verified", detail: "Check the host's certificate and trust settings before reconnecting.")
        case "unauthorized": return FileProblem(title: "Phone access refused", detail: "Reconnect to the host. If access is still refused, pair this phone again.")
        case "storage_unavailable": return FileProblem(title: "Couldn't save the file", detail: "The phone could not save this file. Check its free space and try again.")
        case "host_file_too_large": return hostTooLarge
        case "forbidden": return FileProblem(title: "No access", detail: "The host refused access. Check its shared workspaces and this phone's file permissions.")
        case "not_found": return FileProblem(title: "File not found", detail: "It may have been moved or deleted on the host.")
        case "too_large": return FileProblem(title: "Too large to preview", detail: "This file is over the \(sizeLabel(limit)) limit for viewing on the phone. Download it or open it on your computer.")
        case "unsupported": return FileProblem(title: "No preview for this file type", detail: "This file type can't be previewed on the phone. Download it to open it in another app.")
        case "invalid_path": return unresolved
        case "preview_unavailable": return FileProblem(title: "No preview available", detail: "Office previews need LibreOffice on the host.")
        case "unavailable": return unavailable
        default: return failed
        }
    }
    static let hostTooLarge = FileProblem(title: "Too large to open", detail: "This file is too large to open on your phone (over 32 MB). Open it on your computer.")
    var retryable: Bool { retry || ["Can't reach the host", "Connecting to the host", "Host took too long", "Loading interrupted", "Too many files loading", "Host couldn't serve the file", "Couldn't open the file"].contains(title) }
    static let binary = FileProblem(title: "No preview for this file type", detail: "This file isn't text or a supported image or document. Download it to open it in another app.")
    static let unresolved = FileProblem(title: "Can't open this link", detail: "The path couldn't be resolved to a file in the workspace.")
    static let unreadable = FileProblem(title: "Can't display this file", detail: "The file couldn't be decoded.")
    static let unavailable = FileProblem(title: "Host not connected", detail: "Reconnect to the host to view files.")
    static let failed = FileProblem(title: "Couldn't open the file", detail: "Something went wrong loading it.")
    static let shareFailed = FileProblem(title: "Couldn't share the file", detail: "A private copy for sharing couldn't be prepared.")
}

extension CoreHost {
    /// Wait for the core's receipt, then consume the platform-only buffer exactly once.
    func fetchFile(path: String, kind: FileKind, limit: UInt32) async throws -> FileBytes {
        let id = UUID().uuidString
        defer { discardFile(id) }
        try await send(.file_open(EventFileOpen(now_ms: 0, wall_time_ms: 0, intent_id: id, path: path, kind: kind, max_bytes: limit)))
        let deadline = ContinuousClock.now.advanced(by: .seconds(kind == .preview ? 125 : ((kind == .download || kind == .audio) ? 650 : 40)))
        repeat {
            try Task.checkCancellation()
            let result = try JSONDecoder().decode(OperationsQuery.self, from: query("operations"))
            if let op = result.data?.items.first(where: { $0.intent_id == id }) {
                if op.state == "failed" { throw FileFetchFailure(code: op.error?.code) }
                if op.state == "succeeded" {
                    guard let bytes = takeFile(id) else { throw FileFetchFailure(code: nil) }
                    return bytes
                }
            }
            try await Task.sleep(for: .milliseconds(100))
        } while ContinuousClock.now < deadline
        throw FileFetchFailure(code: "timeout")
    }
}

enum ViewerKind { case text, markdown, image, svg, pdf, office, audio, html, video
    var limit: UInt32 {
        switch self { case .text, .markdown, .html: return 2 * 1024 * 1024; case .svg: return 16 * 1024 * 1024; case .image, .pdf, .office, .audio, .video: return 32 * 1024 * 1024 }
    }
    static func of(_ path: String) -> ViewerKind {
        switch (path as NSString).pathExtension.lowercased() {
        case "png", "jpg", "jpeg", "webp", "gif", "bmp": return .image
        case "svg": return .svg
        case "mp3", "m4a", "wav", "ogg": return .audio
        case "mp4", "m4v", "mov": return .video
        case "html", "htm": return .html
        case "md", "markdown": return .markdown
        case "pdf": return .pdf
        case "pptx", "ppt", "odp", "docx", "doc", "odt", "xlsx", "xls", "ods", "rtf": return .office
        default: return .text
        }
    }
    /// The gateway serves active content (SVG, HTML, scripts, WASM) only as attachments.
    static func fetchKind(_ path: String) -> FileKind {
        switch of(path) {
        case .office: return .preview
        case .svg: return .download
        // Both probe for ranges and are read piece by piece, never whole.
        case .audio, .video: return .audio
        case .html: return .html
        default: return ["html", "htm", "js", "mjs", "cjs", "wasm"].contains((path as NSString).pathExtension.lowercased()) ? .download : .file
        }
    }
}

/// A static page that shows SVG only through `<img>` (no scripts, no fetches) under a
/// CSP that forbids everything but inline style and the data: image itself.
func svgPreviewHTML(_ data: Data) -> String {
    #"<!doctype html><html><head><meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'"><meta name="viewport" content="width=device-width, initial-scale=1, minimum-scale=1, maximum-scale=8, user-scalable=yes"><style>html,body{margin:0;height:100%;background:transparent}body{display:flex;align-items:center;justify-content:center}img{max-width:100%;max-height:100%;object-fit:contain;background:#fff}</style></head><body><img alt="" src="data:image/svg+xml;base64,"# + data.base64EncodedString() + #""></body></html>"#
}

func resolveFilePath(_ path: String, root: String?) -> String? {
    let path = path.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !path.isEmpty, !path.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }), !path.split(separator: "/").contains("..") else { return nil }
    if path.hasPrefix("/") { return path }
    guard let root, root.hasPrefix("/") else { return nil }
    return root.trimmingSuffix("/") + "/" + (path.hasPrefix("./") ? String(path.dropFirst(2)) : path)
}
private extension String { func trimmingSuffix(_ suffix: String) -> String { hasSuffix(suffix) ? String(dropLast(suffix.count)) : self } }

func fileLineRange(_ text: String, line: UInt64?, end: UInt64?) -> NSRange? {
    guard let line, line > 0, line <= UInt64(Int.max) else { return nil }
    let units = Array(text.utf16)
    var starts = [0]
    for (i, unit) in units.enumerated() where unit == 10 { starts.append(i + 1) }
    guard line <= starts.count else { return nil }
    let first = Int(line - 1), last = Int(min(max(end ?? line, line), UInt64(starts.count)))
    let stop = last < starts.count ? starts[last] : units.count
    return NSRange(location: starts[first], length: stop - starts[first])
}

/// Raw UTF-8 chunk ceiling for multi-query Markdown rendering (keeps JSON selectors safely under the core's 64 KiB cap).
let markdownChunkBytes = 30 * 1024
/// Largest Markdown file rendered as formatted blocks, in `markdownChunkBytes` pieces (matches highlight ceiling).
let maxMarkdownBytes = 1024 * 1024

private func isMarkdownHeadingOrRule(_ line: String) -> Bool {
    let trimmed = line.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
    if trimmed.isEmpty { return false }
    var hashes = 0
    var idx = trimmed.startIndex
    while idx < trimmed.endIndex, hashes < 6, trimmed[idx] == "#" {
        hashes += 1
        idx = trimmed.index(after: idx)
    }
    if hashes >= 1 && hashes <= 6 && (idx == trimmed.endIndex || trimmed[idx] == " " || trimmed[idx] == "\t") { return true }
    let stripped = trimmed.trimmingCharacters(in: .whitespaces)
    if stripped.count >= 3 && (stripped.allSatisfy { $0 == "-" } || stripped.allSatisfy { $0 == "*" } || stripped.allSatisfy { $0 == "_" }) { return true }
    return false
}

/// Splits a Markdown document into safe chunks each at most `maxBytes` UTF-8 bytes so files over the
/// core's 64 KiB single-query budget (e.g. a 75 KB audit) render completely without splitting inside
/// fenced code blocks, tables, lists, or paragraphs.
func markdownChunks(_ text: String, maxBytes: Int = markdownChunkBytes) -> [String] {
    if text.isEmpty || text.utf8.count <= maxBytes { return [text] }
    var lines: [String] = []
    var lineBytes: [Int] = []
    let utf8 = text.utf8
    var start = utf8.startIndex
    while start < utf8.endIndex {
        let end = utf8[start...].firstIndex(of: 10).map { utf8.index(after: $0) } ?? utf8.endIndex
        let line = String(text[start..<end])
        lines.append(line)
        lineBytes.append(utf8.distance(from: start, to: end))
        start = end
    }
    var out: [String] = []
    var chunkStart = 0
    var carryPrefix = ""
    while chunkStart < lines.count {
        var chunkBytes = carryPrefix.utf8.count
        var inFence: Character? = nil
        var fenceHeader = ""
        if !carryPrefix.isEmpty {
            let trimmed = String(carryPrefix.drop(while: { $0 == " " || $0 == "\t" || $0 == ">" }))
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                inFence = trimmed.first
                fenceHeader = carryPrefix
            }
        }
        var lastHeadingSplit: Int? = nil
        var lastBlankSplit: Int? = nil
        var lastOutsideFence: Int? = nil
        var splitAt: Int? = nil
        var splitInsideFence = false
        var i = chunkStart
        while i < lines.count {
            let line = lines[i]
            let bytes = lineBytes[i]
            let trimmed = String(line.drop(while: { $0 == " " || $0 == "\t" || $0 == ">" }))
            let isFenceToggle = trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~")
            if i > chunkStart && inFence == nil {
                if isMarkdownHeadingOrRule(line) { lastHeadingSplit = i }
                if lines[i - 1].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { lastBlankSplit = i }
                lastOutsideFence = i
            }
            if i > chunkStart && chunkBytes > 0 && chunkBytes + bytes > maxBytes {
                if let safeSplit = lastHeadingSplit ?? lastBlankSplit ?? lastOutsideFence, safeSplit > chunkStart {
                    splitAt = safeSplit
                } else {
                    splitAt = i
                    splitInsideFence = inFence != nil
                }
                break
            }
            if isFenceToggle, let ch = trimmed.first {
                if inFence == nil {
                    inFence = ch
                    fenceHeader = line.hasSuffix("\n") ? line : line + "\n"
                } else if inFence == ch {
                    inFence = nil
                    fenceHeader = ""
                }
            }
            chunkBytes += bytes
            i += 1
        }
        let end = splitAt ?? lines.count
        var body = carryPrefix
        for k in chunkStart..<end { body += lines[k] }
        if splitInsideFence, let fence = inFence {
            if !body.isEmpty && !body.hasSuffix("\n") { body += "\n" }
            body += fence == "~" ? "~~~" : "```"
        }
        out.append(body)
        carryPrefix = (splitInsideFence && inFence != nil) ? fenceHeader : ""
        chunkStart = end > chunkStart ? end : chunkStart + 1
    }
    return out
}

@MainActor @Observable
final class FileViewerModel: HighlightSource {
    var loading = false
    var problem: FileProblem?
    var text: String?
    var svg: Data?
    var blocks: [MdBlock]?
    var image: UIImage?
    var pdf: PDFDocument?
    var previewAccess: PreviewAccess?
    var audio: FileBytes?
    var video: FileBytes?
    var unsupported: String?
    /// Syntax ranges over `text` (UTF-16), when the host highlighted it.
    var syntax: [DiffRange]?
    @ObservationIgnored private var cachedLines: (FileSplit, [AttributedString])?
    private(set) var bytes: Data?
    /// False when `bytes` are a converted preview (office → PDF), not the original file.
    private(set) var original = false
    /// Set when the host sent only the file's first bytes (shown as a banner; Download fetches the whole file).
    private(set) var partial: FilePartial?
    /// True while fetching the complete source (`full = true`) to upgrade a truncated preview before editing.
    var loadingFullForEdit = false
    /// Last failure when trying to load the complete source before editing.
    var loadFullError: String?
    /// `sha256` of `text` when the core said this device may edit and save it.
    private(set) var editBase: String?
    private var host: CoreHost?
    private var highlights = RenderLRU<RenderResult<[RenderSpan]>>(64)
    @ObservationIgnored private var cachedSplit: FileSplit?
    /// `split()`'s lines in the syntax palette (nil when not highlighted).
    func styledLines() -> [AttributedString]? {
        guard let syntax, let split = split() else { return nil }
        if let cachedLines, cachedLines.0 === split { return cachedLines.1 }
        let lines = fileStyledLines(split, syntax)
        cachedLines = (split, lines)
        return lines
    }
    private func language(_ path: String) -> String {
        let ext = (path as NSString).pathExtension.lowercased()
        switch ext {
        case "svg": return "xml"
        case "htm": return "html"
        default: return ext
        }
    }
    /// Syntax ranges for the editor's `draft` of `path`, highlighted like the viewer.
    func editorSyntax(_ draft: String, path: String) async -> [DiffRange]? {
        let language = language(path)
        guard !language.isEmpty else { return nil }
        return await fileSyntax(draft, language: language)
    }
    /// Highlights a whole file in `highlightChunks` pieces, so files over the core's per-call budget
    /// are colored too; editing re-highlights only the changed pieces (the rest hit the cache).
    /// Nil when no piece could be highlighted.
    private func fileSyntax(_ text: String, language: String) async -> [DiffRange]? {
        guard text.utf16.count <= maxHighlightUnits else { return nil }
        var spans: [RenderSpan] = []
        var any = false
        for chunk in highlightChunks(text) {
            guard let value = await highlight(chunk.text, language: language).value else { continue }
            any = true
            spans += value.map { RenderSpan(start: $0.start + chunk.base, end: $0.end + chunk.base, kind: $0.kind) }
        }
        return any ? highlightRanges(text, spans) : nil
    }
    func clear() { previewAccess?.close(); previewAccess = nil; audio = nil; video = nil; unsupported = nil; syntax = nil; cachedLines = nil; bytes = nil; original = false; partial = nil; loadingFullForEdit = false; loadFullError = nil; editBase = nil; svg = nil; text = nil; blocks = nil; image = nil; pdf = nil; host = nil; highlights = RenderLRU(64); cachedSplit = nil }
    /// `text` split into display lines once, for the line-selectable viewer.
    func split() -> FileSplit? {
        guard let text else { return nil }
        if let cachedSplit, cachedSplit.text == text { return cachedSplit }
        let next = FileSplit(text)
        cachedSplit = next
        return next
    }
    /// `reader` replaces the path fetch (workspace Files reads by root and relative path); a nil
    /// outcome means the host can't serve that read, so the path fetch is used instead.
    func load(host: CoreHost, path: String, reader: ((CoreHost) async throws -> WorkspaceReadOutcome?)? = nil) async {
        clear(); self.host = host; loading = true; problem = nil
        defer { loading = false }
        do {
            let kind = ViewerKind.of(path)
            var read: Data?
            var cut: FilePartial?
            var base: String?
            if let reader, kind != .audio && kind != .video && kind != .image {
                switch try await reader(host) {
                case .bytes(let bytes, let sha256): read = bytes; base = sha256
                case .partial(let bytes, let partial):
                    // SVGs above the 2 MiB edit cap still fall back to /api/file (up to 16 MiB) for full vector preview.
                    if !(kind == .svg && !partial.canLoadFull) {
                        read = bytes; cut = partial
                    }
                case .problem(let problem): throw problem
                case .unsupported(let size, let type): unsupported = "\(FilePartial.label(size)) · \(type)"; return
                case nil: break
                }
            }
            let data: Data
            if let read {
                if kind == .html, let file = try? await host.fetchFile(path: path, kind: .html, limit: kind.limit) {
                    previewAccess = file.takePreviewAccess()
                }
                data = read
            } else {
                do {
                    let file = try await host.fetchFile(path: path, kind: ViewerKind.fetchKind(path), limit: kind.limit)
                    if kind == .audio { audio = file; return }
                    if kind == .video { video = file; return }
                    if kind == .html { previewAccess = file.takePreviewAccess() }
                    data = file.data
                }
                catch let failure as FileFetchFailure { throw FileProblem.of(failure.code, limit: kind.limit) }
            }
            try Task.checkCancellation()
            bytes = data; original = kind != .office && cut == nil; partial = cut
            if cut == nil && (kind == .text || kind == .markdown || kind == .html || kind == .svg) { editBase = base }
            switch kind {
            case .pdf, .office:
                guard let document = PDFDocument(data: data), document.pageCount > 0 else { throw FileProblem.unreadable }
                pdf = document
            case .svg:
                guard !data.isEmpty else { throw FileProblem.unreadable }
                svg = data
                if !data.contains(0), let decoded = String(data: data, encoding: .utf8) {
                    text = decoded
                    try await decorate(decoded, kind: kind, path: path)
                } else {
                    editBase = nil
                }
            case .image:
                guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                      let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 4096] as CFDictionary) else { throw FileProblem.unreadable }
                image = UIImage(cgImage: thumbnail)
            case .audio, .video: break
            case .text, .markdown, .html:
                guard !data.contains(0), let decoded = String(data: data, encoding: .utf8) else { unsupported = "\(FilePartial.label(UInt64(data.count))) · \(fileTypeLabel(path))"; return }
                text = decoded
                try await decorate(decoded, kind: kind, path: path)
            }
        } catch is CancellationError { clear() }
        catch { clear(); problem = (error as? FileProblem) ?? .failed }
    }
    /// Upgrades a truncated text/markdown/HTML/SVG preview (`partial.canLoadFull == true`) to the
    /// complete source (`full = true`) before entering edit mode. Never clears `partial` or permits
    /// editing if the host still returns a truncated or non-UTF-8 result.
    func loadFullForEdit(path: String, fullReader: () async throws -> WorkspaceReadOutcome?) async -> Bool {
        guard !loading, !loadingFullForEdit, let existingPartial = partial, existingPartial.canLoadFull else { return false }
        let kind = ViewerKind.of(path)
        guard kind == .text || kind == .markdown || kind == .html || kind == .svg else { return false }
        loadingFullForEdit = true
        loadFullError = nil
        defer { loadingFullForEdit = false }
        do {
            guard let outcome = try await fullReader() else {
                loadFullError = FileProblem.failed.detail
                return false
            }
            try Task.checkCancellation()
            switch outcome {
            case .bytes(let data, let sha256):
                guard let sha256, !sha256.isEmpty else {
                    loadFullError = "This file is read-only on this device."
                    return false
                }
                guard !data.contains(0), let decoded = String(data: data, encoding: .utf8) else {
                    loadFullError = "Only complete UTF-8 text files can be edited."
                    return false
                }
                bytes = data
                original = true
                partial = nil
                editBase = sha256
                text = decoded
                if kind == .svg { svg = data }
                syntax = nil; cachedLines = nil; blocks = nil
                try await decorate(decoded, kind: kind, path: path)
                return true
            case .partial:
                loadFullError = "This file is too large to load completely for editing on the phone."
                return false
            case .unsupported:
                loadFullError = "Only complete UTF-8 text files can be edited."
                return false
            case .problem(let p):
                loadFullError = p.detail
                return false
            }
        } catch is CancellationError {
            return false
        } catch {
            loadFullError = (error as? FileProblem)?.detail ?? FileProblem.failed.detail
            return false
        }
    }
    /// Syntax colours (S13: plain-text, markdown, HTML, and SVG source use the shared palette) and the markdown preview of `decoded`.
    private func decorate(_ decoded: String, kind: ViewerKind, path: String) async throws {
        if (kind == .text || kind == .markdown || kind == .html || kind == .svg), !language(path).isEmpty {
            let ranges = await fileSyntax(decoded, language: language(path))
            try Task.checkCancellation()
            if let ranges, text == decoded { syntax = ranges }
        }
        if kind == .markdown, let rendered = await renderMarkdown(decoded) {
            try Task.checkCancellation()
            if text == decoded { blocks = rendered }
        }
    }

    private func renderMarkdown(_ decoded: String) async -> [MdBlock]? {
        guard decoded.utf8.count <= maxMarkdownBytes else { return nil }
        var out: [MdBlock] = []
        for chunk in markdownChunks(decoded) {
            guard let part = await renderMarkdownChunk(chunk) else { return nil }
            out += part
        }
        return out
    }

    private func renderMarkdownChunk(_ chunk: String) async -> [MdBlock]? {
        if let data = await utility("markdown", chunk),
           let parsed = try? JSONDecoder().decode(MarkdownQuery.self, from: data).data {
            return markdownBlocks(parsed.nodes)
        }
        // Only split further when JSON escaping pushed a chunk past the 64 KiB selector cap.
        guard let selectorData = try? JSONSerialization.data(withJSONObject: ["utility": "markdown", "text": chunk]),
              selectorData.count > 64 * 1024 else { return nil }
        let mid = chunk.index(chunk.startIndex, offsetBy: chunk.count / 2)
        let split = chunk[mid...].firstIndex(of: "\n") ?? chunk[..<mid].lastIndex(of: "\n")
        guard let split, split > chunk.startIndex, chunk.index(after: split) < chunk.endIndex else { return nil }
        let next = chunk.index(after: split)
        guard let first = await renderMarkdownChunk(String(chunk[..<next])),
              let second = await renderMarkdownChunk(String(chunk[next...])) else { return nil }
        return first + second
    }
    /// Shows the text a save just wrote in place; its hash is the base of the next save.
    func applySaved(_ saved: FileSaved, path: String) async {
        let kind = ViewerKind.of(path)
        guard kind == .text || kind == .markdown || kind == .html || kind == .svg else { return }
        let encoded = Data(saved.text.utf8)
        text = saved.text
        bytes = encoded; original = true; partial = nil; loadFullError = nil
        if kind == .svg { svg = encoded }
        editBase = saved.sha256
        // The old colours and preview describe the old text.
        syntax = nil; cachedLines = nil; blocks = nil
        try? await decorate(saved.text, kind: kind, path: path)
    }
    private func utility(_ utility: String, _ text: String, language: String? = nil) async -> Data? {
        guard let host, text.utf8.count <= 64 * 1024 else { return nil }
        var payload = ["utility": utility, "text": text]
        payload["language"] = language
        guard let data = try? JSONSerialization.data(withJSONObject: payload), data.count <= 64 * 1024,
              let selector = String(data: data, encoding: .utf8) else { return nil }
        return try? await host.query(selector)
    }
    func cachedHighlight(_ code: String, language: String) -> RenderResult<[RenderSpan]>? { highlights[language + "\u{0}" + code] }
    func highlight(_ code: String, language: String) async -> RenderResult<[RenderSpan]> {
        let key = language + "\u{0}" + code
        if let cached = highlights[key] { return cached }
        let data = await utility("highlight", code, language: language)
        let result = RenderResult(data.flatMap { try? JSONDecoder().decode(HighlightQuery.self, from: $0).data?.spans })
        highlights[key] = result
        return result
    }
}

@MainActor enum ViewerPreferences {
    static var htmlPreview = false
    static var markdownFullWidth = false
}

struct ViewerRequest: Identifiable {
    let id = UUID()
    let citation: FileCitation
    var hostID: String? = nil
    var workspaceID: String? = nil
    var hostLabel: String? = nil
    /// A video opened from its preview tile: that tap was the play tap.
    var play = false
    /// Shows this recorded skill's text instead of the file at `citation`.
    var skill: SkillUseTarget? = nil
}
struct FileViewer: View {
    let browse: BrowseModel
    let workspaceID: String
    let citation: FileCitation
    /// Reads the file some other way than by path (see `FileViewerModel.load`).
    var reader: ((CoreHost) async throws -> WorkspaceReadOutcome?)? = nil
    /// Pushed inside a navigation stack (no own stack, no Done button).
    var previewRoot: String? = nil
    var embedded = false
    /// Files-tab files the core may save back (`workspace_file_save`); nil for citations (no Edit).
    var editTarget: FileEditTarget? = nil
    /// Shown as a compact subtitle when the file was routed to another paired device.
    var hostLabel: String? = nil
    var autoplay = false
    /// A skill a chat opened: read-only text from the host's record of that use, never by path, so
    /// there is nothing to edit, download or share.
    var skill: SkillUseTarget? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.lineSelection) private var lineSelection
    @Environment(\.adaptive) private var adaptive
    @Environment(\.scenePhase) private var scenePhase
    @State private var model = FileViewerModel()
    @State private var source = false
    @State private var htmlPreview = false
    @State private var htmlChoiceLoaded = false
    @State private var fullWidth = ViewerPreferences.markdownFullWidth
    @State private var attempt = 0
    @State private var share: SharedFile?
    @State private var host: CoreHost?
    /// The finished download the share sheet shows; deleted once the user really sent or saved it.
    @State private var sharing: Download?
    @State private var watched: (host: String, path: String)?
    @State private var tracked: (host: String, path: String)?
    @State private var downloadProblem: FileProblem?
    @State private var editor: FileEditor?
    @State private var activeEditTarget: FileEditTarget?
    @State private var linkedFile: ViewerRequest?
    @State private var ambiguousLink: AmbiguousFileChoice?
    private var title: String { skill?.name ?? (citation.path as NSString).lastPathComponent }
    private var suppliedReader: ((CoreHost) async throws -> WorkspaceReadOutcome?)? {
        guard let skill else { return reader }
        return { host in try await host.readSkillUse(skill) }
    }
    private var path: String? {
        if skill != nil { return nil }
        // An attached video is named by id: never resolved against a workspace.
        if isAttachedVideoPath(citation.path) { return citation.path }
        return resolveFilePath(citation.path, root: browse.state.workspaces?.items.first { $0.workspace_id == workspaceID }?.path)
    }
    private var resolvedEditTarget: FileEditTarget? {
        if let editTarget { return editTarget }
        if skill != nil || isAttachedVideoPath(citation.path) { return nil }
        return resolveWorkspaceFileTarget(
            absPath: path,
            preferredWorkspaceID: workspaceID,
            workspaces: browse.state.workspaces?.items ?? []
        )
    }
    private var loadTaskID: String {
        let t = resolvedEditTarget
        return "\(attempt)|\(t?.workspaceID ?? "")|\(t?.root ?? "")|\(t?.path ?? "")"
    }
    var body: some View {
        loaded
        .accessibleSheet(item: $share, onDismiss: { SharedFile.cleanup(); sharing = nil }) { [sharing = sharing] file in
            ShareFile(url: file.url) { if let sharing { removeDownload(sharing) } }
        }
        .alert(downloadProblem?.title ?? "", isPresented: Binding(get: { downloadProblem != nil }, set: { if !$0 { downloadProblem = nil } }), presenting: downloadProblem) { _ in
            Button("OK", role: .cancel) {}
        } message: { problem in Text(problem.detail) }
        .environment(\.openURL, OpenURLAction { url in
            if url.scheme == citationScheme, let link = parseCitationURL(url) {
                let cited = skill.map { skillCitation(link, skillPath: $0.path) } ?? link
                switch resolveFileCitation(cited, originHostID: browse.hostID, originWorkspaceID: workspaceID, slices: deviceSlices(browse)) {
                case .direct(let hostID, let ws, let label):
                    linkedFile = ViewerRequest(citation: cited, hostID: hostID, workspaceID: ws, hostLabel: label)
                case .ambiguous(let cited, let candidates):
                    ambiguousLink = AmbiguousFileChoice(citation: cited, candidates: candidates)
                }
                return .handled
            }
            return safeLinkUrl(url.absoluteString) != nil ? .systemAction : .discarded
        })
        .confirmationDialog(
            "Choose device for \(ambiguousLink.map { ($0.citation.path as NSString).lastPathComponent } ?? "file")",
            isPresented: Binding(get: { ambiguousLink != nil }, set: { if !$0 { ambiguousLink = nil } }),
            titleVisibility: .visible
        ) {
            if let choice = ambiguousLink {
                ForEach(choice.candidates) { target in
                    let detail = [target.workspaceLabel, target.offline ? "Offline" : nil].compactMap { $0 }.joined(separator: " · ")
                    let label = detail.isEmpty ? target.hostLabel : "\(target.hostLabel) · \(detail)"
                    Button(label) {
                        ambiguousLink = nil
                        linkedFile = ViewerRequest(
                            citation: choice.citation,
                            hostID: target.hostID,
                            workspaceID: target.workspaceID,
                            hostLabel: target.hostID != browse.hostID ? target.hostLabel : nil
                        )
                    }
                }
                Button("Cancel", role: .cancel) { ambiguousLink = nil }
            }
        }
        .accessibleSheet(item: $linkedFile) { request in
            let targetBrowse = request.hostID.map { browse.pinned($0) } ?? browse
            FileViewer(browse: targetBrowse, workspaceID: request.workspaceID ?? workspaceID, citation: request.citation, hostLabel: request.hostLabel)
        }
    }
    /// Split from `body` so the type checker finishes in time.
    private var loaded: some View {
        Group {
            if embedded { page } else { NavigationStack { page } }
        }
        .tint(VerdeTheme.accent).foregroundStyle(VerdeTheme.text).font(VerdeTheme.ui())
        .task(id: loadTaskID) {
            source = citation.line != nil
            if !htmlChoiceLoaded { htmlPreview = ViewerPreferences.htmlPreview; htmlChoiceLoaded = true }
            let reader = suppliedReader
            guard path != nil || reader != nil, let session = browse.session else { model.problem = .unresolved; return }
            await session.start()
            guard let host = session.host else { self.host = nil; model.problem = skill == nil ? FileProblem.unavailable : FileProblem.skill("offline"); return }
            self.host = host
            var activeTarget = resolvedEditTarget
            if activeTarget == nil, reader == nil, let resolvedPath = path {
                activeTarget = await resolveWorkspaceEditTarget(
                    host: host,
                    absPath: resolvedPath,
                    preferredWorkspaceID: workspaceID,
                    workspaces: browse.state.workspaces?.items ?? []
                )
            }
            activeEditTarget = activeTarget
            if let activeTarget, editor?.target != activeTarget, editor?.editing != true {
                editor = FileEditor(browse: browse, target: activeTarget)
            }
            let activeReader: ((CoreHost) async throws -> WorkspaceReadOutcome?)? = reader ?? activeTarget.map { target in
                { host in
                    try await host.readWorkspaceFile(workspaceID: target.workspaceID, root: target.root, path: target.path, limit: ViewerKind.of(target.path).limit)
                }
            }
            await model.load(host: host, path: path ?? citation.path, reader: activeReader)
        }
        .onChange(of: browse.hostID) { dismiss(); model.clear(); host = nil }
        .onChange(of: browse.state.host?.auth_state) { _, state in if state != "paired" { dismiss(); model.clear(); host = nil } }
        .onAppear { track(true) }
        .onChange(of: scenePhase) { _, phase in watch(phase == .active) }
        // A download goes on without its screen (`DownloadCenter`).
        .onDisappear { model.clear(); host = nil; share?.remove(); track(false) }
        .onChange(of: transfer?.state) { before, state in
            // Finished while the user was looking: straight on to sharing or saving it.
            // Not over an edit, another file or a message; the strip's Share button stays.
            if state == .finished, let before, before != .finished, scenePhase == .active,
               !editing, linkedFile == nil, ambiguousLink == nil, downloadProblem == nil { shareDownload() }
        }
        .onChange(of: path) { track(false); track(true) }
    }
    private var editing: Bool { editor?.editing == true }
    private var page: some View {
        Group {
            if let editor, editor.editing {
                FileEditText(text: Binding(get: { editor.draft }, set: { editor.draft = $0 }), editable: !editor.saving,
                             syntax: model.text == editor.draft ? model.syntax ?? [] : [],
                             highlight: { [model, path = citation.path] draft in await model.editorSyntax(draft, path: path) },
                             onSave: { saveEdit(overwrite: false) }, onCancel: { editor.cancel() })
            }
            else if model.loading { ProgressView("Loading file…") }
            else if let problem = model.problem {
                VStack(spacing: 8) {
                    Text(problem.title).font(VerdeTheme.ui(17, bold: true)).multilineTextAlignment(.center)
                    Text(problem.detail).foregroundStyle(VerdeTheme.muted).multilineTextAlignment(.center)
                    if canDownload {
                        Button { export() } label: { Label("Download file", systemImage: "arrow.down.circle") }
                            .buttonStyle(PrimaryButtonStyle(fullWidth: false)).padding(.top, 8)
                    }
                    if problem.retryable { Button("Retry") { attempt += 1 }.padding(.top, 4) }
                }.textSelection(.enabled).padding()
            }
            else if let detail = model.unsupported {
                VStack(spacing: 12) {
                    Text("No preview for this file type").font(VerdeTheme.ui(17, bold: true))
                    Text(detail).foregroundStyle(VerdeTheme.muted)
                    if canDownload { Button("Download file") { export() }.buttonStyle(PrimaryButtonStyle(fullWidth: false)) }
                }.textSelection(.enabled).padding()
            }
            else if let audio = model.audio { NativeAudio(file: audio) }
            else if let video = model.video { NativeVideo(file: video, autoplay: autoplay) }
            else if htmlPreview, ViewerKind.of(citation.path) == .html, let text = model.text { HTMLPreview(source: text, location: PreviewLocation(document: path ?? citation.path, root: previewRoot ?? browse.state.workspaces?.items.first { $0.workspace_id == workspaceID }?.path), access: model.previewAccess) }
            else if let pdf = model.pdf { NativePDF(document: pdf) }
            else if let image = model.image { ZoomImage(image: image) }
            else if let svg = model.svg, !source || model.text == nil { SVGPreview(html: svgPreviewHTML(svg)) }
            else if let blocks = model.blocks, !source {
                ScrollView {
                    MarkdownBlocks(blocks: blocks, source: model)
                        .padding()
                        .frame(maxWidth: adaptive.tier.wide && !fullWidth ? transcriptTextWidth : .infinity, alignment: .leading)
                        .frame(maxWidth: .infinity)
                }
                .accessibilityIdentifier("file-markdown")
            }
            else if lineSelection != nil, let split = model.split() { SelectableFileText(split: split, target: citeLines, styled: model.styledLines()) }
            else if let text = model.text { FileText(text: text, target: fileLineRange(text, line: citation.line, end: citation.end_line), syntax: model.syntax) }
            // Before the first load starts nothing above applies. An empty Group would drop this
            // page's title and `.task`, so a pushed viewer stayed blank and never loaded.
            else { ProgressView("Loading file…") }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity).background(VerdeTheme.background)
        .safeAreaInset(edge: .top, spacing: 0) {
            if editing { if let error = editor?.error { saveErrorBanner(error) } }
            else {
                VStack(spacing: 0) {
                    if let transfer {
                        DownloadBanner(item: transfer, retry: { retryDownload(transfer) }, share: { shareDownload() }, remove: { removeDownload(transfer) })
                    }
                    if let partial = model.partial, !model.loading, model.problem == nil { partialBanner(partial) }
                }
            }
        }
        .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
        // While editing, Cancel replaces back (and swipe-back), so unsaved changes can't be left
        // without the "Discard your changes?" prompt.
        .navigationBarBackButtonHidden(editing)
        .interactiveDismissDisabled(editing)
        .toolbar {
            if let editor, editor.editing { editToolbar(editor) }
            else { viewToolbar }
        }
        .alert("This file changed on the computer", isPresented: Binding(get: { editor?.conflict == true }, set: { if !$0 { editor?.conflict = false } })) {
            Button("Reload", role: .destructive) { editor?.reload(); attempt += 1 }
            Button("Overwrite") { saveEdit(overwrite: true) }
            Button("Keep Editing", role: .cancel) {}
        } message: {
            Text("Reload shows the computer's version and discards your edits. Overwrite replaces the computer's version with yours.")
        }
        .alert("Discard your changes?", isPresented: Binding(get: { editor?.confirmDiscard == true }, set: { if !$0 { editor?.confirmDiscard = false } })) {
            Button("Discard", role: .destructive) { editor?.discard() }
            Button("Keep Editing", role: .cancel) {}
        }
    }
    @ToolbarContentBuilder private func editToolbar(_ editor: FileEditor) -> some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            BarButton("Cancel") { editor.cancel() }
                .disabled(editor.saving)
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("Cancel editing")
                .accessibilityIdentifier("file-edit-cancel")
        }
        if let hostLabel, !hostLabel.isEmpty {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 0) {
                    Text((citation.path as NSString).lastPathComponent).font(VerdeTheme.ui(15, bold: true)).lineLimit(1)
                    Text("\(hostLabel) · Editing").font(VerdeTheme.ui(12)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
        ToolbarItem(placement: .confirmationAction) {
            Button { saveEdit(overwrite: false) } label: {
                if editor.saving { ProgressView().accessibilityLabel("Saving") }
                else { Text("Save").bold().frame(minWidth: 44, minHeight: 44).contentShape(Rectangle()) }
            }
            .disabled(!editor.canSave)
            .keyboardShortcut("s", modifiers: .command)
            .accessibilityLabel(editor.saving ? "Saving" : "Save file")
            .accessibilityIdentifier("file-edit-save")
        }
    }
    @ToolbarContentBuilder private var viewToolbar: some ToolbarContent {
        if !embedded { ToolbarItem(placement: .cancellationAction) { BarButton("Done", bold: true) { dismiss() } } }
        if let hostLabel, !hostLabel.isEmpty {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 0) {
                    Text(title).font(VerdeTheme.ui(15, bold: true)).lineLimit(1)
                    Text(hostLabel).font(VerdeTheme.ui(12)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
        ToolbarItemGroup(placement: .primaryAction) {
            if model.loadingFullForEdit {
                ProgressView()
                    .frame(minWidth: 44, minHeight: 44)
                    .accessibilityLabel("Loading full file for editing")
            } else if canEdit, let editor {
                BarButton("Edit") { beginEdit(editor) }
                    .keyboardShortcut("e", modifiers: .command)
                    .accessibilityLabel("Edit file")
                    .accessibilityIdentifier("file-edit")
            } else if canLoadFullForEdit, let editor {
                BarButton("Edit") { loadFullAndBeginEdit(editor) }
                    .keyboardShortcut("e", modifiers: .command)
                    .accessibilityLabel("Load full file to edit")
                    .accessibilityIdentifier("file-edit-load-full")
            }
            if ViewerKind.of(citation.path) == .html, model.text != nil {
                Button { htmlPreview.toggle(); ViewerPreferences.htmlPreview = htmlPreview } label: { Label(htmlPreview ? "Source" : "Preview", systemImage: htmlPreview ? "chevron.left.forwardslash.chevron.right" : "eye").frame(minWidth: 44, minHeight: 44) }
                    .accessibilityLabel(htmlPreview ? "Show source" : "Preview")
            }
            if model.blocks != nil, !source, adaptive.tier.wide {
                Button(fullWidth ? "Readable" : "Full width") {
                    fullWidth.toggle()
                    ViewerPreferences.markdownFullWidth = fullWidth
                }
                .frame(minWidth: 44, minHeight: 44)
                .hoverEffect()
                .accessibilityLabel(fullWidth ? "Readable width" : "Full width")
                .accessibilityIdentifier("file-width-toggle")
            }
            if model.blocks != nil || (model.svg != nil && model.text != nil) {
                Button(source ? "Preview" : "Source") { source.toggle() }
                    .frame(minWidth: 44, minHeight: 44)
                    .hoverEffect()
                    .accessibilityLabel(source ? "Preview" : "Show source")
                    .accessibilityIdentifier("file-mode-toggle")
            }
            if canDownload {
                Button { export() } label: { Image(systemName: "square.and.arrow.up").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle()) }.accessibilityLabel("Share or open file")
            }
        }
    }
    /// Edit is offered for complete text the core marked editable, outside any load or problem.
    private var canEdit: Bool {
        guard let editor, !model.loading, !model.loadingFullForEdit, model.problem == nil, model.unsupported == nil else { return false }
        return editor.canBegin(path: citation.path, text: model.text, base: model.editBase, partial: model.partial != nil)
    }
    /// Truncated preview that can safely load the complete file (`full = true`) before opening the editor.
    private var canLoadFullForEdit: Bool {
        guard let editor, !editor.editing, !editor.blocked,
              !model.loading, !model.loadingFullForEdit,
              model.problem == nil, model.unsupported == nil,
              model.text != nil,
              let partial = model.partial, partial.canLoadFull,
              host != nil, (activeEditTarget ?? resolvedEditTarget) != nil else { return false }
        let kind = ViewerKind.of(citation.path)
        return kind == .text || kind == .markdown || kind == .html || kind == .svg
    }
    private func beginEdit(_ editor: FileEditor) {
        guard canEdit, let text = model.text, let base = model.editBase else { return }
        editor.begin(text: text, base: base)
    }
    private func loadFullAndBeginEdit(_ editor: FileEditor) {
        guard canLoadFullForEdit, let host, let target = activeEditTarget ?? resolvedEditTarget else { return }
        Task {
            let loaded = await model.loadFullForEdit(path: path ?? citation.path) {
                try await host.readWorkspaceFile(
                    workspaceID: target.workspaceID,
                    root: target.root,
                    path: target.path,
                    limit: ViewerKind.of(target.path).limit,
                    full: true
                )
            }
            if loaded, canEdit, let text = model.text, let base = model.editBase {
                editor.begin(text: text, base: base)
            }
        }
    }
    /// Save (or Overwrite after a conflict); a success shows the saved text in place.
    private func saveEdit(overwrite: Bool) {
        // Belt-and-suspenders guard: never save over a truncated preview.
        guard model.partial == nil, let editor, editor.editing, !editor.saving else { return }
        guard overwrite || editor.canSave else { return }
        Task {
            let saved = overwrite ? await editor.overwrite() : await editor.save()
            if let saved { await model.applySaved(saved, path: citation.path) }
        }
    }
    /// The last failed save, above the draft (the draft is kept).
    private func saveErrorBanner(_ message: String) -> some View {
        Text(message).font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.danger)
            .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            .padding(.horizontal, 12).padding(.vertical, 6).frame(minHeight: 36)
            .background(VerdeTheme.alternate).accessibilityIdentifier("file-save-error")
    }
    /// One line above a cut file, with full-source edit upgrade (when within the edit cap) and download.
    private func partialBanner(_ partial: FilePartial) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(partial.text).font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.muted).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
                if model.loadingFullForEdit {
                    ProgressView().accessibilityLabel("Loading full file")
                } else if canLoadFullForEdit, let editor {
                    Button("Load full to edit") { loadFullAndBeginEdit(editor) }
                        .font(VerdeTheme.ui(13, bold: true))
                        .accessibilityIdentifier("file-partial-load-full")
                }
                if canDownload {
                    Button("Download") { export() }.font(VerdeTheme.ui(13, bold: true))
                }
            }
            if let loadError = model.loadFullError {
                Text(loadError).font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.danger)
                    .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                    .accessibilityIdentifier("file-partial-load-error")
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 6).frame(minHeight: 36)
        .background(VerdeTheme.alternate).accessibilityElement(children: .contain).accessibilityIdentifier("file-partial")
    }
    /// The cited lines (1-based), highlighted in the selectable viewer.
    private var citeLines: ClosedRange<Int>? {
        guard let line = citation.line, line > 0, line <= UInt64(Int.max) else { return nil }
        let first = Int(line)
        return first...max(first, Int(clamping: citation.end_line ?? line))
    }
    /// This file's download, also one started earlier. Its banner replaces the Download buttons.
    private var transfer: Download? {
        guard skill == nil else { return nil }
        return DownloadCenter.current(browse.session?.store.downloads, path: path)
    }
    private var canDownload: Bool { path != nil && host != nil && transfer == nil && model.problem != .hostTooLarge }
    /// Shares the original file (Save to Files included): the preview's bytes when they are the original,
    /// else downloads it.
    private func export() {
        guard transfer == nil, let path, let host, let hostID = browse.hostID else { return }
        if model.original, let bytes = model.bytes { return write(bytes, name: (path as NSString).lastPathComponent) }
        report { await browse.hosts.downloads.start(hostID, host: host, path: path) }
    }
    private func retryDownload(_ item: Download) {
        guard let hostID = browse.hostID, let host = browse.session?.host else { downloadProblem = .unavailable; return }
        report { await browse.hosts.downloads.retry(hostID, host: host, item) }
    }
    private func removeDownload(_ item: Download) {
        guard let host = browse.session?.host else { return }
        Task { await browse.hosts.downloads.remove(host, item) }
    }
    /// The share sheet gets a copy with the file's own name; the private file stays until it was taken.
    private func shareDownload() {
        guard share == nil, let item = transfer, item.state == .finished, let hostID = browse.hostID else { return }
        do {
            guard let url = browse.hosts.downloads.file(hostID, item) else { throw CocoaError(.fileNoSuchFile) }
            let copy = try SharedFile(copying: url, name: (item.path as NSString).lastPathComponent)
            sharing = item
            share = copy
        } catch { downloadProblem = .shareFailed }
    }
    private func report(_ action: @escaping () async -> String?) {
        Task {
            if let refused = await action() { downloadProblem = FileProblem(title: "Couldn't download the file", detail: refused) }
        }
    }
    /// Tells `DownloadCenter` which file this screen shows, for as long as it exists.
    private func track(_ open: Bool) {
        if open, tracked == nil, let hostID = browse.hostID, let path, skill == nil {
            tracked = (hostID, path)
            browse.hosts.downloads.opened(hostID, path)
        } else if !open, let old = tracked {
            tracked = nil
            browse.hosts.downloads.closed(old.host, old.path)
        }
        watch(open && scenePhase == .active)
    }
    /// And whether the user is looking at it.
    private func watch(_ open: Bool) {
        if open, watched == nil, let hostID = browse.hostID, let path, skill == nil {
            watched = (hostID, path)
            browse.hosts.downloads.watch(hostID, path)
        } else if !open, let old = watched {
            watched = nil
            browse.hosts.downloads.unwatch(old.host, old.path)
        }
    }
    private func write(_ data: Data, name: String) {
        do { share = try SharedFile(data, name: name) } catch { downloadProblem = .shareFailed }
    }
}

private struct NativePDF: UIViewRepresentable {
    let document: PDFDocument
    func makeUIView(context: Context) -> PDFView { let v = PDFView(); v.autoScales = true; v.displayMode = .singlePageContinuous; v.backgroundColor = UIColor(VerdeTheme.background); return v }
    func updateUIView(_ view: PDFView, context: Context) { if view.document !== document { view.document = document } }
}
/// JavaScript off, no persistent storage, no navigation beyond the initial static page.
private struct SVGPreview: UIViewRepresentable {
    let html: String
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.allowsLinkPreview = false
        view.isOpaque = false
        view.backgroundColor = UIColor(VerdeTheme.background); view.scrollView.backgroundColor = UIColor(VerdeTheme.background)
        return view
    }
    func updateUIView(_ view: WKWebView, context: Context) {
        guard context.coordinator.html != html else { return }
        context.coordinator.html = html
        view.loadHTMLString(html, baseURL: nil)
    }
    @MainActor final class Coordinator: NSObject, WKNavigationDelegate {
        var html: String?
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            action.request.url?.absoluteString == "about:blank" ? .allow : .cancel
        }
    }
}
private struct FileText: UIViewRepresentable {
    let text: String
    let target: NSRange?
    var syntax: [DiffRange]? = nil
    final class Coordinator { var shown: String?; var styled = false }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> UITextView { let v = UITextView(); v.isEditable = false; v.font = UIFont(name: "JetBrainsMonoNF-Regular", size: 13); v.backgroundColor = UIColor(VerdeTheme.background); v.textColor = UIColor(VerdeTheme.text); v.textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12); return v }
    func updateUIView(_ view: UITextView, context: Context) {
        let styled = syntax != nil
        guard context.coordinator.shown != text || context.coordinator.styled != styled else { return }
        let first = context.coordinator.shown != text
        context.coordinator.shown = text
        context.coordinator.styled = styled
        view.attributedText = fileAttributedText(text, syntax: syntax ?? [], font: view.font ?? .monospacedSystemFont(ofSize: 13, weight: .regular))
        if first, let target { view.selectedRange = target; DispatchQueue.main.async { view.scrollRangeToVisible(target) } }
    }
}

/// The file in the syntax palette as UIKit text.
func fileAttributedText(_ text: String, syntax: [DiffRange], font: UIFont) -> NSAttributedString {
    let out = NSMutableAttributedString(string: text, attributes: [.font: font, .foregroundColor: UIColor(VerdeTheme.text)])
    let length = out.length
    for range in syntax where range.end <= length {
        if let color = tokenColor(range.kind) {
            out.addAttribute(.foregroundColor, value: UIColor(color), range: NSRange(location: range.start, length: range.end - range.start))
        }
    }
    return out
}

/// Each line of `split` in the syntax palette; `ranges` are UTF-16 offsets into the whole text and
/// may span lines.
func fileStyledLines(_ split: FileSplit, _ ranges: [DiffRange]) -> [AttributedString] {
    let sorted = ranges.sorted { $0.start < $1.start }
    var next = 0
    return split.lines.enumerated().map { index, line in
        let start = split.starts[index]
        let end = start + (line as NSString).length
        while next < sorted.count && sorted[next].end <= start { next += 1 }
        var local: [StyledRange] = []
        var j = next
        while j < sorted.count && sorted[j].start < end {
            let r = sorted[j]
            if let attributes = tokenAttributes(r.kind) {
                local.append(StyledRange(start: max(r.start, start) - start, end: min(r.end, end) - start, attributes: attributes))
            }
            j += 1
        }
        return styledText(line, local)
    }
}
private struct ZoomImage: UIViewRepresentable {
    let image: UIImage
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> UIScrollView {
        let view = UIScrollView(); view.minimumZoomScale = 1; view.maximumZoomScale = 6; view.delegate = context.coordinator
        let imageView = UIImageView(image: image); imageView.contentMode = .scaleAspectFit; imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]; view.addSubview(imageView); context.coordinator.image = imageView
        return view
    }
    func updateUIView(_ view: UIScrollView, context: Context) { context.coordinator.image?.image = image; context.coordinator.image?.frame = view.bounds }
    final class Coordinator: NSObject, UIScrollViewDelegate { var image: UIImageView?; func viewForZooming(in scrollView: UIScrollView) -> UIView? { image } }
}

/// An explicit Share action is the only disk write. Files are protected and excluded
/// from backups; dismissal/sign-out removes them, and next launch sweeps crashes.
struct SharedFile: Identifiable {
    let id = UUID()
    let url: URL
    static var directory: URL { FileManager.default.temporaryDirectory.appendingPathComponent("verde-share", isDirectory: true) }
    init(_ data: Data, name: String) throws {
        let folder = Self.directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
        var target = folder.appendingPathComponent(name.isEmpty ? "file" : (name as NSString).lastPathComponent)
        do {
            try data.write(to: target, options: [.atomic, .completeFileProtection])
            var values = URLResourceValues(); values.isExcludedFromBackup = true; try target.setResourceValues(values)
            url = target
        } catch { try? FileManager.default.removeItem(at: folder); throw error }
    }
    init(copying source: URL, name: String) throws {
        let folder = Self.directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
        var target = folder.appendingPathComponent((name as NSString).lastPathComponent)
        do {
            try FileManager.default.copyItem(at: source, to: target)
            // A copy keeps its source's class, and a download's is weaker (`DownloadFiles`).
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: target.path)
            var values = URLResourceValues(); values.isExcludedFromBackup = true; try target.setResourceValues(values)
            url = target
        } catch { try? FileManager.default.removeItem(at: folder); throw error }
    }
    func remove() { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    static func cleanup() { try? FileManager.default.removeItem(at: directory) }
}
private struct ShareFile: UIViewControllerRepresentable {
    let url: URL
    /// The user sent or saved the file, rather than closing the sheet or only printing or copying it.
    let taken: () -> Void
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        controller.completionWithItemsHandler = { activity, completed, _, _ in
            if completed, let activity, activity != .print, activity != .copyToPasteboard { taken() }
        }
        return controller
    }
    func updateUIViewController(_ view: UIActivityViewController, context: Context) {}
}

func fileTypeLabel(_ path: String) -> String {
    let ext = (path as NSString).pathExtension
    return ext.isEmpty ? "Binary file" : ext.uppercased() + " file"
}

private struct NativeAudio: View {
    let file: FileBytes
    @State private var player: AVPlayer?
    @State private var playing = false
    @State private var position = 0.0
    @State private var duration = 1.0
    @State private var editing = false
    @State private var failed = false
    private let clock = Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()
    var body: some View {
        VStack(spacing: 16) {
            if failed { Text("Can't play this audio file. Download it to open it in another app.").textSelection(.enabled) }
            else {
                Button(playing ? "Pause" : "Play") {
                    guard let player else { return }
                    if playing { player.pause() } else { if position >= duration { player.seek(to: .zero) }; player.play() }
                    playing.toggle()
                }.buttonStyle(PrimaryButtonStyle(fullWidth: false)).frame(minHeight: 44).disabled(player == nil)
                Slider(value: $position, in: 0...max(duration, 1), onEditingChanged: { active in
                    editing = active
                    if !active { player?.seek(to: CMTime(seconds: position, preferredTimescale: 600)) }
                }).accessibilityLabel("Playback position")
                Text("\(audioTime(position)) / \(audioTime(duration))").monospacedDigit().textSelection(.enabled)
            }
        }.padding(24)
        .onAppear {
            if let audio = file.audio { player = AVPlayer(playerItem: AVPlayerItem(asset: audio.asset)) }
            else if let url = file.url { player = AVPlayer(url: url) }
            else { failed = true }
        }
        .onReceive(clock) { _ in
            guard let player else { return }
            failed = player.currentItem?.status == .failed
            if let time = player.currentItem?.duration.seconds, time.isFinite, time > 0 { duration = time }
            if !editing { position = max(0, min(duration, player.currentTime().seconds.isFinite ? player.currentTime().seconds : 0)) }
            if player.timeControlStatus == .paused { playing = false }
        }
        .onDisappear { player?.pause(); player = nil }
    }
}

/// The system player over the same ranged reads: standard controls, and it plays at once only when
/// opened from a preview tile.
private struct NativeVideo: View {
    let file: FileBytes
    let autoplay: Bool
    @State private var player: AVPlayer?
    @State private var failed = false
    /// Category to restore on close when this viewer switched the session to playback.
    @State private var priorCategory: AVAudioSession.Category?
    private let clock = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()
    var body: some View {
        Group {
            if failed {
                Text("Can't play this video. Download it to open it in another app.")
                    .multilineTextAlignment(.center).textSelection(.enabled).padding(24)
            } else if let player { SystemPlayer(player: player).accessibilityIdentifier("file-video") }
            else { ProgressView("Loading file…") }
        }
        .onAppear {
            guard player == nil else { return }
            guard let asset = file.audio?.asset ?? file.url.map({ AVURLAsset(url: $0) }) else { failed = true; return }
            let item = AVPlayerItem(asset: asset)
            // Don't pull a whole long video ahead of what is watched.
            item.preferredForwardBufferDuration = 30
            let next = AVPlayer(playerItem: item)
            player = next
            // The app's ambient session is muted by the silent switch; a video the user opened should
            // be heard. A Live call or voice session (record/playback categories) is left alone.
            let audio = AVAudioSession.sharedInstance()
            let prior = audio.category
            if prior == .ambient || prior == .soloAmbient, (try? audio.setCategory(.playback, mode: .moviePlayback)) != nil {
                priorCategory = prior
            }
            if autoplay { next.play() }
        }
        .onReceive(clock) { _ in if player?.currentItem?.status == .failed { failed = true } }
        .onDisappear {
            player?.pause(); player?.replaceCurrentItem(with: nil); player = nil
            let audio = AVAudioSession.sharedInstance()
            if let prior = priorCategory, audio.category == .playback, audio.mode == .moviePlayback {
                try? audio.setCategory(prior, mode: .default, options: [])
            }
            priorCategory = nil
        }
    }
}
private struct SystemPlayer: UIViewControllerRepresentable {
    let player: AVPlayer
    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        // The file's reader closes with the viewer, so playback can't outlive it.
        controller.allowsPictureInPicturePlayback = false
        return controller
    }
    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        if controller.player !== player { controller.player = player }
    }
}
private func audioTime(_ seconds: Double) -> String { String(format: "%d:%02d", Int(seconds) / 60, Int(seconds) % 60) }

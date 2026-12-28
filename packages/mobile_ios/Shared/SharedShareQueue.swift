import Foundation
import UniformTypeIdentifiers

/// Supported non-text attachment kinds shared between the main app and the Share Extension.
/// Add future document/file types here so composer ingestion, share validation, and transcript
/// chips pick them up from one place.
enum SharedAttachmentKind: String, Codable, Equatable {
    case image
    case pdf

    var badge: String {
        switch self {
        case .image: return "IMG"
        case .pdf: return "PDF"
        }
    }
}

enum SharedAttachmentSupport {
    /// 25 MiB per-file ceiling shared with `client_core` and daemon file staging.
    static let maxFileBytes: Int = 25 * 1024 * 1024
    static let maxItems: Int = 16
    /// All attachments of one draft together, as `client_core` allows.
    static let maxDraftBytes: Int = 100 * 1024 * 1024
    /// Chunk size for `draft_attachment_chunk` (1 MiB raw -> ~1.33 MiB base64).
    static let stageChunkBytes: Int = 1024 * 1024
    /// Attachments larger than this stream via `draft_attachment_chunk` instead of inline `draft_set`.
    static let inlineThresholdBytes: Int = 512 * 1024

    private static let pdfMIMEs: Set<String> = ["application/pdf", "application/x-pdf"]
    private static let genericMIMEs: Set<String> = ["", "*/*", "application/octet-stream"]
    private static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "webp", "gif", "heic", "heif", "bmp"]

    static func classify(mime: String?, name: String, utTypeIdentifier: String? = nil) -> SharedAttachmentKind? {
        if let utTypeIdentifier, let ut = UTType(utTypeIdentifier) {
            if ut.conforms(to: .pdf) { return .pdf }
            if ut.conforms(to: .image) { return .image }
        }
        let cleanMime = (mime ?? "").split(separator: ";").first.map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let ext = (name as NSString).pathExtension.lowercased()
        if cleanMime.hasPrefix("image/") { return .image }
        if pdfMIMEs.contains(cleanMime) { return .pdf }
        if genericMIMEs.contains(cleanMime) {
            if ext == "pdf" { return .pdf }
            if imageExtensions.contains(ext) { return .image }
        }
        return nil
    }

    static func canonicalMIME(kind: SharedAttachmentKind) -> String {
        switch kind {
        case .image: return "image/jpeg"
        case .pdf: return "application/pdf"
        }
    }

    static func typeBadge(mime: String, name: String) -> String {
        let cleanMime = mime.split(separator: ";").first.map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if pdfMIMEs.contains(cleanMime) { return "PDF" }
        let ext = (name as NSString).pathExtension.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if !ext.isEmpty && ext.count <= 6 && ext.allSatisfy({ $0.isLetter || $0.isNumber }) {
            return ext
        }
        if let slash = cleanMime.firstIndex(of: "/") {
            let sub = String(cleanMime[cleanMime.index(after: slash)...]).uppercased()
            if !sub.isEmpty { return String(sub.prefix(6)) }
        }
        return "FILE"
    }

    static func formatFileSize(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "" }
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1024 * 1024 { return "\((bytes + 512) / 1024) KB" }
        let mb = Double(bytes) / (1024.0 * 1024.0)
        return String(format: "%.1f MB", mb)
    }

    /// One-line UTF-8 filename safe for the daemon (`<= 120` bytes, no separators or control chars).
    static func sanitizeFileName(_ raw: String?) -> String {
        let cleaned = (raw ?? "").map { ch -> Character in
            if ch == "/" || ch == "\\" || ch.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }) {
                return "_"
            }
            return ch
        }
        var name = String(cleaned).trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty || name == "." || name == ".." { return "file" }
        let ns = name as NSString
        let rawExt = ns.pathExtension
        let ext = (!rawExt.isEmpty && rawExt.count <= 10 && name.contains(".")) ? ".\(rawExt)" : ""
        var stem = ext.isEmpty ? name : String(name.dropLast(ext.count))
        while (stem + ext).utf8.count > 120 && !stem.isEmpty {
            stem.removeLast()
        }
        name = (stem + ext).trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "file" : name
    }
}

enum ShareRejectReason: String, Codable, Equatable {
    case tooLarge = "too_large"
    case unsupportedType = "unsupported_type"
    case unreadable
    case tooMany = "too_many"
}

struct SharedShareIssue: Codable, Equatable {
    let name: String
    let reason: ShareRejectReason
}

struct SharedShareItemManifest: Codable, Equatable, Identifiable {
    let id: String
    let name: String
    let mime: String
    let kind: SharedAttachmentKind
    let byteSize: Int64
    let relativePath: String
}

struct SharedShareManifest: Codable, Equatable {
    let id: String
    let createdAtMs: Int64
    let initialText: String
    let items: [SharedShareItemManifest]
    let issues: [SharedShareIssue]
}

struct IncomingShareFile {
    let name: String
    let mime: String?
    let utTypeIdentifier: String?
    let sourceURL: URL
}

struct SharedShareBatch: Identifiable, Equatable {
    let id: String
    let initialText: String
    let items: [SharedShareItemManifest]
    let issues: [SharedShareIssue]
    let directory: URL

    func fileURL(for item: SharedShareItemManifest) -> URL {
        directory.appendingPathComponent(item.relativePath)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: directory)
    }
}

enum SharedShareQueue {
    static let defaultAppGroupID = "group.dev.verdeai.app"
    static let infoKey = "VerdeAppGroup"
    private static let inboxFolderName = "ShareInbox"
    private static let manifestFileName = "manifest.json"
    private static let staleAgeSeconds: TimeInterval = 24 * 60 * 60

    static var appGroupID: String {
        if let value = Bundle.main.object(forInfoDictionaryKey: infoKey) as? String, !value.isEmpty {
            return value
        }
        return defaultAppGroupID
    }

    /// Parses `verde://share?id=<batchID>`, validating that the batch ID is safe as a path component.
    static func parseShareURL(_ url: URL) -> String? {
        guard url.scheme?.lowercased() == "verde",
              url.host?.lowercased() == "share",
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let id = comps.queryItems?.first(where: { $0.name == "id" })?.value,
              isSafeBatchID(id) else {
            return nil
        }
        return id
    }

    static func shareURL(batchID: String) -> URL? {
        guard isSafeBatchID(batchID) else { return nil }
        var comps = URLComponents()
        comps.scheme = "verde"
        comps.host = "share"
        comps.queryItems = [URLQueryItem(name: "id", value: batchID)]
        return comps.url
    }

    static func isSafeBatchID(_ value: String) -> Bool {
        guard !value.isEmpty && value.count <= 64 else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 48 && scalar.value <= 57) ||
            (scalar.value >= 65 && scalar.value <= 90) ||
            (scalar.value >= 97 && scalar.value <= 122) ||
            scalar == "-" || scalar == "_"
        }
    }

    static func inboxDirectory(baseDirectory: URL? = nil) -> URL? {
        let base: URL
        if let baseDirectory {
            base = baseDirectory
        } else if let groupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) {
            base = groupURL.appendingPathComponent("Library/Caches", isDirectory: true)
        } else {
            return nil
        }
        return base.appendingPathComponent(inboxFolderName, isDirectory: true)
    }

    /// Stages incoming files into the App Group inbox, enforcing image/PDF allowlist, 25 MB limit,
    /// and 16-item cap. Returns nil only if the shared container is unavailable.
    static func stageFiles(
        _ inputs: [IncomingShareFile],
        initialText: String,
        baseDirectory: URL? = nil
    ) -> SharedShareBatch? {
        guard let inbox = inboxDirectory(baseDirectory: baseDirectory) else { return nil }
        let fm = FileManager.default
        try? fm.createDirectory(at: inbox, withIntermediateDirectories: true)
        pruneStale(in: inbox)

        let batchID = UUID().uuidString
        let batchDir = inbox.appendingPathComponent(batchID, isDirectory: true)
        do {
            try fm.createDirectory(at: batchDir, withIntermediateDirectories: true)
        } catch {
            return nil
        }

        var items: [SharedShareItemManifest] = []
        var issues: [SharedShareIssue] = []

        let capped = Array(inputs.prefix(SharedAttachmentSupport.maxItems))
        if inputs.count > capped.count {
            issues.append(SharedShareIssue(name: "", reason: .tooMany))
        }

        for (index, input) in capped.enumerated() {
            let safeName = SharedAttachmentSupport.sanitizeFileName(input.name)
            guard let kind = SharedAttachmentSupport.classify(
                mime: input.mime,
                name: safeName,
                utTypeIdentifier: input.utTypeIdentifier
            ) else {
                issues.append(SharedShareIssue(name: safeName, reason: .unsupportedType))
                continue
            }

            let fileSize = (try? input.sourceURL.resourceValues(forKeys: [.fileSizeKey]).fileSize)
                ?? (try? fm.attributesOfItem(atPath: input.sourceURL.path)[.size] as? Int)
            if let fileSize, fileSize > SharedAttachmentSupport.maxFileBytes {
                issues.append(SharedShareIssue(name: safeName, reason: .tooLarge))
                continue
            }

            let ext: String
            let finalName: String
            switch kind {
            case .image:
                let rawExt = (safeName as NSString).pathExtension.lowercased()
                ext = rawExt.isEmpty ? "img" : rawExt
                finalName = safeName
            case .pdf:
                ext = "pdf"
                finalName = safeName.lowercased().hasSuffix(".pdf") ? safeName : "\(safeName).pdf"
            }
            let relative = "item-\(index).\(ext)"
            let destURL = batchDir.appendingPathComponent(relative)

            let copiedBytes = copyFileBounded(from: input.sourceURL, to: destURL, limitBytes: SharedAttachmentSupport.maxFileBytes)
            if copiedBytes == -2 {
                try? fm.removeItem(at: destURL)
                issues.append(SharedShareIssue(name: finalName, reason: .tooLarge))
                continue
            }
            if copiedBytes <= 0 {
                try? fm.removeItem(at: destURL)
                issues.append(SharedShareIssue(name: finalName, reason: .unreadable))
                continue
            }

            let prefix = kind == .image ? "img-" : "file-"
            items.append(SharedShareItemManifest(
                id: prefix + UUID().uuidString,
                name: finalName,
                mime: kind == .pdf ? "application/pdf" : (input.mime?.lowercased().hasPrefix("image/") == true ? input.mime!.lowercased() : "image/jpeg"),
                kind: kind,
                byteSize: Int64(copiedBytes),
                relativePath: relative
            ))
        }

        let manifest = SharedShareManifest(
            id: batchID,
            createdAtMs: Int64(Date().timeIntervalSince1970 * 1000),
            initialText: initialText.trimmingCharacters(in: .whitespacesAndNewlines),
            items: items,
            issues: issues
        )
        let manifestURL = batchDir.appendingPathComponent(manifestFileName)
        guard let encoded = try? JSONEncoder().encode(manifest) else {
            try? fm.removeItem(at: batchDir)
            return nil
        }
        do {
            try encoded.write(to: manifestURL, options: [.atomic, .completeFileProtection])
        } catch {
            try? fm.removeItem(at: batchDir)
            return nil
        }
        return SharedShareBatch(
            id: manifest.id,
            initialText: manifest.initialText,
            items: manifest.items,
            issues: manifest.issues,
            directory: batchDir
        )
    }

    static func loadBatch(id: String, baseDirectory: URL? = nil) -> SharedShareBatch? {
        guard isSafeBatchID(id), let inbox = inboxDirectory(baseDirectory: baseDirectory) else { return nil }
        pruneStale(in: inbox)
        let batchDir = inbox.appendingPathComponent(id, isDirectory: true)
        let manifestURL = batchDir.appendingPathComponent(manifestFileName)
        guard let data = try? Data(contentsOf: manifestURL),
              let manifest = try? JSONDecoder().decode(SharedShareManifest.self, from: data) else {
            return nil
        }
        return SharedShareBatch(
            id: manifest.id,
            initialText: manifest.initialText,
            items: manifest.items,
            issues: manifest.issues,
            directory: batchDir
        )
    }

    static func cleanupBatch(id: String, baseDirectory: URL? = nil) {
        guard isSafeBatchID(id), let inbox = inboxDirectory(baseDirectory: baseDirectory) else { return }
        let batchDir = inbox.appendingPathComponent(id, isDirectory: true)
        try? FileManager.default.removeItem(at: batchDir)
    }

    static func formatIssues(_ issues: [SharedShareIssue]) -> String? {
        guard !issues.isEmpty else { return nil }
        var parts: [String] = []
        let tooLarge = issues.filter { $0.reason == .tooLarge }
        let unsupported = issues.filter { $0.reason == .unsupportedType }
        let unreadable = issues.filter { $0.reason == .unreadable }
        let tooMany = issues.filter { $0.reason == .tooMany }
        if tooLarge.count == 1 { parts.append("\(tooLarge[0].name) is over the 25 MB limit.") }
        else if tooLarge.count > 1 { parts.append("\(tooLarge.count) files are over the 25 MB limit.") }
        if unsupported.count == 1 { parts.append("\(unsupported[0].name) isn't supported yet (images and PDFs only).") }
        else if unsupported.count > 1 { parts.append("\(unsupported.count) files aren't supported yet (images and PDFs only).") }
        if unreadable.count == 1 { parts.append("Couldn't read \(unreadable[0].name).") }
        else if unreadable.count > 1 { parts.append("Couldn't read \(unreadable.count) files.") }
        if !tooMany.isEmpty { parts.append("Up to \(SharedAttachmentSupport.maxItems) files can be shared at once.") }
        return parts.joined(separator: " ")
    }

    /// Streams `source` into `destination`, aborting with `-2` if the byte count exceeds `limitBytes`,
    /// or `-1` on read/write error. Never loads a 25 MB+ file into memory at once.
    private static func copyFileBounded(from source: URL, to destination: URL, limitBytes: Int) -> Int {
        guard let input = InputStream(url: source) else { return -1 }
        FileManager.default.createFile(atPath: destination.path, contents: nil, attributes: [
            .protectionKey: FileProtectionType.completeUnlessOpen
        ])
        guard let output = OutputStream(url: destination, append: false) else { return -1 }
        input.open()
        output.open()
        defer {
            input.close()
            output.close()
        }
        let bufferSize = 64 * 1024
        var buffer = [UInt8](repeating: 0, count: bufferSize)
        var total = 0
        while input.hasBytesAvailable {
            let read = input.read(&buffer, maxLength: bufferSize)
            if read < 0 { return -1 }
            if read == 0 { break }
            total += read
            if total > limitBytes { return -2 }
            var written = 0
            while written < read {
                let n = buffer.withUnsafeBytes { raw -> Int in
                    guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return -1 }
                    return output.write(base.advanced(by: written), maxLength: read - written)
                }
                if n <= 0 { return -1 }
                written += n
            }
        }
        return total
    }

    private static func pruneStale(in inbox: URL) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: inbox, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let cutoff = Date().addingTimeInterval(-staleAgeSeconds)
        for entry in entries {
            if let modified = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate),
               modified < cutoff {
                try? fm.removeItem(at: entry)
            }
        }
    }
}

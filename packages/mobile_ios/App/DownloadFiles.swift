import Foundation

/// One transfer handed to iOS's background downloader. `offset` is the file position of its first byte.
struct SystemTask: Codable {
    /// How a transfer ended while no core was there to hear about it. Never holds the pass or a URL.
    struct Result: Codable {
        var status: UInt16?
        var headers: [Header] = []
        var failure: TransportFailure?
    }
    var id: SystemTaskID
    var offset: Int64
    /// Last byte asked for (inclusive), or nil for the rest of the file.
    var end: Int64?
    var result: Result?
}

/// What verde needs to continue one download after its process ended (core-api.md §13).
struct DownloadRecord: Codable {
    var id: String
    var path: String
    var transport: DownloadTransport
    var created: Date
    /// From the last `download_write`: which version of the host's file the saved bytes belong to.
    var total: Int64?
    var validator: String?
    /// Transfers iOS still runs, or finished and nobody joined yet.
    var tasks: [SystemTask] = []
}

/// Private partial files and their records, in one folder per host:
/// `<id>.json` (record), `<id>.part` (the file so far) and `<id>.<offset>.body` (bytes iOS handed
/// over that the core hasn't accepted yet).
///
/// Protection is `completeUntilFirstUserAuthentication`: iOS wakes verde for a finished transfer
/// while the phone is locked, and it must then read a record and open, cut and extend an existing
/// file. `complete` forbids that, and `completeUnlessOpen` can't reopen a file while locked. The
/// folder is excluded from backup and iOS never empties it by itself. Names and paths are never logged.
final class DownloadFiles: @unchecked Sendable {
    static let protection = FileProtectionType.completeUntilFirstUserAuthentication
    /// A download nobody came back to is removed after this long.
    static let keep: TimeInterval = 7 * 24 * 60 * 60

    /// The partial file no longer holds the bytes before the wanted offset.
    struct Gap: Error {}

    let root: URL
    private let lock = NSRecursiveLock()
    private var manager: FileManager { .default }

    init(root: URL) { self.root = root }

    static func live() -> DownloadFiles? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            .map { DownloadFiles(root: $0.appendingPathComponent("Downloads", isDirectory: true)) }
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock(); defer { lock.unlock() }
        return try body()
    }

    /// Host and download IDs name files, so nothing else may reach the disk.
    private func folder(_ host: String) -> URL? {
        HostsModel.validID(host) ? root.appendingPathComponent(host, isDirectory: true) : nil
    }
    private func url(_ host: String, _ id: String, _ suffix: String) -> URL? {
        guard HostsModel.validID(id), id.utf8.count <= 64 else { return nil }
        return folder(host)?.appendingPathComponent(id + "." + suffix, isDirectory: false)
    }
    func part(_ host: String, _ id: String) -> URL? { url(host, id, "part") }
    private func body(_ host: String, _ id: String, _ offset: Int64) -> URL? { url(host, id, "\(offset).body") }

    /// Creates `folder` private to this device: protected, and never in a backup.
    static func prepare(_ folder: URL) throws {
        guard !FileManager.default.fileExists(atPath: folder.path) else { return }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.protectionKey: protection])
        var url = folder
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    // MARK: Records

    func create(_ host: String, _ record: DownloadRecord) throws {
        try locked {
            guard let folder = folder(host) else { throw CocoaError(.fileWriteInvalidFileName) }
            try Self.prepare(root)
            try Self.prepare(folder)
            try save(host, record)
        }
    }

    private func save(_ host: String, _ record: DownloadRecord) throws {
        guard let url = url(host, record.id, "json") else { throw CocoaError(.fileWriteInvalidFileName) }
        try JSONEncoder().encode(record).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func record(_ host: String, _ id: String) -> DownloadRecord? {
        locked {
            guard let url = url(host, id, "json"), let data = try? Data(contentsOf: url),
                  let record = try? JSONDecoder().decode(DownloadRecord.self, from: data), record.id == id else { return nil }
            return record
        }
    }

    /// Changes a record in place; a deleted download stays deleted.
    @discardableResult
    func update(_ host: String, _ id: String, _ change: (inout DownloadRecord) -> Void) throws -> Bool {
        try locked {
            guard var record = record(host, id) else { return false }
            change(&record)
            try save(host, record)
            return true
        }
    }

    /// A host's records, oldest first. Files that belong to none of them are deleted.
    func records(_ host: String) -> [DownloadRecord] {
        locked {
            guard let folder = folder(host),
                  let names = try? manager.contentsOfDirectory(atPath: folder.path) else { return [] }
            let records = names.filter { $0.hasSuffix(".json") }.compactMap { record(host, String($0.dropLast(5))) }
            let known = Set(records.map(\.id))
            for name in names where !known.contains(String(name.prefix(while: { $0 != "." }))) {
                try? manager.removeItem(at: folder.appendingPathComponent(name))
            }
            return records.sorted { $0.created < $1.created }
        }
    }

    // MARK: Bytes

    func length(_ host: String, _ id: String) -> Int64 {
        guard let url = part(host, id), let size = try? manager.attributesOfItem(atPath: url.path)[.size] as? NSNumber else { return 0 }
        return size.int64Value
    }

    /// Opens the partial file for one attempt, following `download_write`. The file is cut before the
    /// new version is named: a crash in between leaves too few bytes, never bytes of two versions.
    func open(_ host: String, _ write: EffectDownloadWrite) throws -> FileHandle {
        try locked {
            guard let url = part(host, write.download_id) else { throw CocoaError(.fileWriteInvalidFileName) }
            if !manager.fileExists(atPath: url.path) {
                guard manager.createFile(atPath: url.path, contents: nil, attributes: [.protectionKey: Self.protection]) else { throw CocoaError(.fileWriteUnknown) }
            }
            if write.truncate, length(host, write.download_id) < write.offset { throw Gap() }
            let handle = try FileHandle(forWritingTo: url)
            do {
                if write.truncate { try handle.truncate(atOffset: UInt64(write.offset)) }
                guard try update(host, write.download_id, { $0.total = write.total; $0.validator = write.validator }) else { throw CocoaError(.fileNoSuchFile) }
                try handle.seek(toOffset: UInt64(write.offset))
                return handle
            } catch { try? handle.close(); throw error }
        }
    }

    /// Takes over the temporary file iOS deletes as soon as its delegate callback returns.
    func adopt(_ host: String, _ id: String, offset: Int64, from temporary: URL) throws {
        try locked {
            guard record(host, id) != nil, let target = body(host, id, offset) else { throw CocoaError(.fileNoSuchFile) }
            try? manager.removeItem(at: target)
            try manager.moveItem(at: temporary, to: target)
            try manager.setAttributes([.protectionKey: Self.protection], ofItemAtPath: target.path)
        }
    }

    func bodyLength(_ host: String, _ id: String, offset: Int64) -> Int64? {
        guard let url = body(host, id, offset), let size = try? manager.attributesOfItem(atPath: url.path)[.size] as? NSNumber else { return nil }
        return size.int64Value
    }

    func dropBody(_ host: String, _ id: String, offset: Int64) {
        if let url = body(host, id, offset) { try? manager.removeItem(at: url) }
    }

    /// Copies an adopted body into the partial file at its own offset.
    func join(_ host: String, _ write: EffectDownloadWrite, bodyAt offset: Int64) throws {
        guard let url = body(host, write.download_id, offset) else { throw CocoaError(.fileNoSuchFile) }
        let source = try FileHandle(forReadingFrom: url)
        defer { try? source.close() }
        let target = try open(host, write)
        defer { try? target.close() }
        while let chunk = try autoreleasepool(invoking: { try source.read(upToCount: 1024 * 1024) }), !chunk.isEmpty {
            try target.write(contentsOf: chunk)
        }
        // The record is about to say these bytes are saved.
        try target.synchronize()
    }

    // MARK: Removal

    func delete(_ host: String, _ id: String) {
        locked {
            guard HostsModel.validID(id), let folder = folder(host) else { return }
            for name in (try? manager.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasPrefix(id + ".") {
                try? manager.removeItem(at: folder.appendingPathComponent(name))
            }
        }
    }

    func deleteAll(_ host: String) {
        locked { if let folder = folder(host) { try? manager.removeItem(at: folder) } }
    }

    /// Hosts with a folder here, also ones that are no longer paired.
    func hosts() -> [String] {
        ((try? manager.contentsOfDirectory(atPath: root.path)) ?? []).filter(HostsModel.validID)
    }
}

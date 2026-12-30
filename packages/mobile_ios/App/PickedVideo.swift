import CoreTransferable
import Foundation
import UniformTypeIdentifiers

/// Owns the private copy of the picker file until the composer finishes staging it.
final class PickedVideo: Transferable, Sendable {
    enum ImportError: Error, Equatable {
        case unreadable
        case unreadablePhoto
        case tooLarge
    }

    let url: URL
    let name: String
    let mime: String
    let byteCount: Int

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            try PickedVideo(copying: received.file)
        }
    }

    init(copying source: URL) throws {
        let values = try source.resourceValues(forKeys: [.fileSizeKey, .contentTypeKey, .isRegularFileKey])
        guard values.isRegularFile == true, let size = values.fileSize, size > 0 else { throw ImportError.unreadable }
        guard size <= SharedAttachmentSupport.maxFileBytes else { throw ImportError.tooLarge }
        let originalName = source.lastPathComponent
        let extensionType = UTType(filenameExtension: source.pathExtension)
        let type = [extensionType, values.contentType].compactMap { $0 }
            .first { $0.preferredMIMEType?.hasPrefix("video/") == true }
        mime = type?.preferredMIMEType ?? "application/octet-stream"
        if source.pathExtension.isEmpty, let ext = type?.preferredFilenameExtension {
            name = SharedAttachmentSupport.sanitizeFileName("\(originalName).\(ext)")
        } else {
            name = SharedAttachmentSupport.sanitizeFileName(originalName)
        }
        // The provider's URL is valid only within its import callback.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        url = directory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        do {
            try FileManager.default.copyItem(at: source, to: url)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        byteCount = size
    }

    deinit {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    /// Deliver one bounded buffer at a time and reject a partial read before referencing the blob.
    func readChunks(_ consume: (Int, Data) async throws -> Void) async throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var offset = 0
        while offset < byteCount {
            try Task.checkCancellation()
            let count = min(SharedAttachmentSupport.stageChunkBytes, byteCount - offset)
            guard let chunk = try handle.read(upToCount: count), !chunk.isEmpty else { throw ImportError.unreadable }
            try await consume(offset, chunk)
            offset += chunk.count
        }
        if let extra = try handle.read(upToCount: 1), !extra.isEmpty { throw ImportError.unreadable }
    }
}

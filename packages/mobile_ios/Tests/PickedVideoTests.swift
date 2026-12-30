import XCTest
@testable import VerdeApp

final class PickedVideoTests: XCTestCase {
    func testPickerFileSurvivesProviderRemovalAndStreamsOriginalBytes() async throws {
        let sourceDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: sourceDirectory) }
        let source = sourceDirectory.appendingPathComponent("My Trip.MOV")
        let chunkSize = SharedAttachmentSupport.stageChunkBytes
        var original = Data(repeating: 7, count: chunkSize)
        original.append(contentsOf: [1, 2, 3])
        try original.write(to: source)

        var picked: PickedVideo? = try PickedVideo(copying: source)
        let copy = try XCTUnwrap(picked?.url)
        XCTAssertEqual(picked?.name, "My Trip.MOV")
        XCTAssertEqual(picked?.mime, "video/quicktime")
        XCTAssertEqual(picked?.byteCount, original.count)
        try FileManager.default.removeItem(at: source)

        var received = Data()
        var chunkSizes: [Int] = []
        try await picked?.readChunks { offset, chunk in
            XCTAssertEqual(offset, received.count)
            chunkSizes.append(chunk.count)
            received.append(chunk)
        }
        XCTAssertEqual(chunkSizes, [chunkSize, 3])
        XCTAssertEqual(received, original)
        picked = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.deletingLastPathComponent().path))
    }

    func testOversizedPickerFileIsRejectedBeforeCopying() throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mp4")
        try Data([0]).write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        let handle = try FileHandle(forWritingTo: source)
        try handle.truncate(atOffset: UInt64(SharedAttachmentSupport.maxFileBytes + 1))
        try handle.close()
        XCTAssertThrowsError(try PickedVideo(copying: source)) {
            XCTAssertEqual($0 as? PickedVideo.ImportError, .tooLarge)
        }
    }
}

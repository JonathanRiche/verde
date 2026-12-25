import os
import XCTest

final class SystemLogTests: XCTestCase {
    /// The scheme keeps the system log off stderr: xcodebuild's pipe blocks the main thread once a
    /// busy test Mac stops reading it, and SwiftUI logs a warning on every pass over a test-hosted root.
    func testTheSystemLogDoesNotGoToTheTestPipe() throws {
        let marker = "system log marker \(UUID().uuidString)"
        let pipe = Pipe(), reader = pipe.fileHandleForReading.fileDescriptor
        fflush(stderr)
        let real = dup(STDERR_FILENO)
        XCTAssertGreaterThanOrEqual(real, 0)
        XCTAssertGreaterThanOrEqual(fcntl(reader, F_SETFL, O_NONBLOCK), 0)
        XCTAssertGreaterThanOrEqual(dup2(pipe.fileHandleForWriting.fileDescriptor, STDERR_FILENO), 0)
        Logger(subsystem: "dev.verdeai.app.tests", category: "stderr").error("\(marker, privacy: .public)")
        // Shows that the pipe really stands in for stderr.
        fputs("direct\n", stderr)
        fflush(stderr)
        dup2(real, STDERR_FILENO)
        close(real)
        var bytes = [UInt8](repeating: 0, count: 16_384), written = ""
        while case let count = read(reader, &bytes, bytes.count), count > 0 {
            written += String(decoding: bytes[..<count], as: UTF8.self)
        }
        XCTAssertTrue(written.contains("direct"), written)
        XCTAssertFalse(written.contains(marker), written)
    }
}

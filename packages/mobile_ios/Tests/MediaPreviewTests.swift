import XCTest
@testable import VerdeApp

final class MediaPreviewTests: XCTestCase {
    private func cite(_ path: String, kind: String = "code") -> MarkdownNode {
        MarkdownNode(kind: kind, start: 0, end: 1, text: path, citation: FileCitation(path: path))
    }
    private func paragraph(_ nodes: [MarkdownNode]) -> MarkdownNode {
        MarkdownNode(kind: "paragraph", start: 0, end: 1, children: nodes)
    }

    func testCitationsAreDistinctOrderedMediaOutsideCodeBlocks() {
        let blocks = markdownBlocks([
            paragraph([cite("/w/b.png"), cite("/w/main.swift"), cite("/w/a.MP4", kind: "link"), cite("/w/b.png")]),
            MarkdownNode(kind: "code_block", start: 0, end: 1, text: "/w/hidden.png"),
            MarkdownNode(kind: "quote", start: 0, end: 1, children: [paragraph([cite("shots/c d.webp")])]),
        ])
        XCTAssertEqual(mediaCitations(blocks).map(\.path), ["/w/b.png", "/w/a.MP4", "shots/c d.webp"])
    }

    func testStripIsCappedPerMessage() {
        let blocks = markdownBlocks([paragraph((0..<20).map { cite("/w/\($0).png") })])
        XCTAssertEqual(mediaCitations(blocks).map(\.path), (0..<12).map { "/w/\($0).png" })
    }

    func testKindsAndRangedFetch() {
        for path in ["a.png", "a.JPG", "a.jpeg", "a.webp", "a.gif", "a.bmp"] { XCTAssertEqual(MediaKind.of(path), .image, path) }
        for path in ["a.mp4", "a.M4V", "a.mov"] {
            XCTAssertEqual(MediaKind.of(path), .video, path)
            XCTAssertEqual(ViewerKind.fetchKind(path), .audio, path)
        }
        for path in ["a.svg", "a.webm", "a.pdf", "a.mp3", "mp4"] { XCTAssertNil(MediaKind.of(path), path) }
        XCTAssertTrue(RangeAudio.isVideo("https://h.example/api/file?download=1&path=/w/a%20b.mp4"))
        XCTAssertFalse(RangeAudio.isVideo("https://h.example/api/file?download=1&path=/w/a.mp3"))
    }

    func testLimitsSizesAndLabels() {
        XCTAssertEqual(MediaLimits.image(metered: false), 16 * 1024 * 1024)
        XCTAssertEqual(MediaLimits.image(metered: true), 4 * 1024 * 1024)
        XCTAssertEqual(MediaLimits.poster(metered: false), 4 * 1024 * 1024)
        XCTAssertEqual(MediaLimits.poster(metered: true), 1024 * 1024)
        XCTAssertEqual(mediaBoxSize(CGSize(width: 1000, height: 1000)), CGSize(width: 160, height: 160))
        XCTAssertEqual(mediaBoxSize(CGSize(width: 4000, height: 100)), CGSize(width: 240, height: 160))
        XCTAssertEqual(mediaBoxSize(CGSize(width: 10, height: 1000)), CGSize(width: 96, height: 160))
        XCTAssertEqual(mediaDurationLabel(5.2), "0:05")
        XCTAssertEqual(mediaDurationLabel(125), "2:05")
        XCTAssertNil(mediaDurationLabel(.nan))
        XCTAssertNil(mediaDurationLabel(nil))
    }

    func testFailuresDecideWhatTheTileDoes() {
        if case .tapToLoad = mediaFailure("too_large", metered: true) {} else { XCTFail("metered") }
        if case .missing = mediaFailure("too_large", metered: false) {} else { XCTFail("too large") }
        if case .missing = mediaFailure("not_found", metered: true) {} else { XCTFail("missing") }
        for code in ["offline", "busy", "timeout", "cancelled", nil] {
            if case .unavailable = mediaFailure(code, metered: false) {} else { XCTFail(code ?? "nil") }
        }
    }

    func testCacheEvictsOldestExpiresMissesAndClearsPerHost() {
        var cache = MediaCache(limit: 4096)
        cache.put("a", host: "h1", MediaThumbnail(), cost: 2048)
        cache.put("b", host: "h2", MediaThumbnail(), cost: 2048)
        XCTAssertNotNil(cache.value("a"))
        cache.put("c", host: "h1", MediaThumbnail(), cost: 2048)
        XCTAssertNil(cache.value("b"))
        XCTAssertNotNil(cache.value("a"))
        XCTAssertEqual(cache.bytes, 4096)
        cache.clear(host: "h1")
        XCTAssertEqual(cache.bytes, 0)
        let now = Date()
        cache.miss("m", host: "h1", now: now)
        XCTAssertTrue(cache.missed("m", now: now.addingTimeInterval(59)))
        XCTAssertFalse(cache.missed("m", now: now.addingTimeInterval(61)))
    }

    func testCacheKeyFollowsTheMessageText() {
        let first = mediaCacheKey(hostID: "h", workspaceID: "w", path: "/w/shot.png", text: "one")
        XCTAssertEqual(first, mediaCacheKey(hostID: "h", workspaceID: "w", path: "/w/shot.png", text: "one"))
        XCTAssertNotEqual(first, mediaCacheKey(hostID: "h", workspaceID: "w", path: "/w/shot.png", text: "two"))
    }

    func testMeteredAloneIsNotANewNetwork() {
        XCTAssertEqual(NetworkState(available: true, id: "a", metered: true), NetworkState(available: true, id: "a"))
    }
}

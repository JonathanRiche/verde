import XCTest
@testable import VerdeApp

/// Memory saves name the version the draft started from.
final class CompanionMemoryTests: XCTestCase {
    private let view = CompanionMemoryView(companion_id: "m", loaded: true, soul: "calm", memory: "- tea",
                                           topics: [CompanionMemoryTopic(name: "verde", body: "the app", fingerprint: "t1")],
                                           fingerprints: CompanionMemoryViewFingerprints(soul: "s1", user: "u1", memory: "m1"))

    private func now(_ file: String) -> CompanionMemoryFile {
        CompanionMemoryFile(file: file, title: "T", body: "old", fingerprint: "old").current(in: view)
    }

    func testEachFileCarriesItsOwnVersion() {
        XCTAssertEqual(now("soul"), CompanionMemoryFile(file: "soul", title: "T", body: "calm", fingerprint: "s1"))
        XCTAssertEqual(now("user"), CompanionMemoryFile(file: "user", title: "T", body: "", fingerprint: "u1"))
        XCTAssertEqual(now("memory"), CompanionMemoryFile(file: "memory", title: "T", body: "- tea", fingerprint: "m1"))
        XCTAssertEqual(now("topics/verde"), CompanionMemoryFile(file: "topics/verde", title: "T", body: "the app", fingerprint: "t1"))
        XCTAssertEqual(now("topics/gone"), CompanionMemoryFile(file: "topics/gone", title: "T", body: "", fingerprint: ""))
    }

    func testSaveSendsTheVersionWhenKnown() {
        func text(_ value: JSONValue?) -> String? {
            if case .string(let text)? = value { return text }
            return nil
        }
        let params = now("soul").params(companionID: "m", text: "mine")
        XCTAssertEqual(text(params["id"]), "m")
        XCTAssertEqual(text(params["file"]), "soul")
        XCTAssertEqual(text(params["body"]), "mine")
        XCTAssertEqual(text(params["expected_fingerprint"]), "s1")
        XCTAssertNil(CompanionMemoryFile(file: "soul", title: "T", body: "").params(companionID: "m", text: "x")["expected_fingerprint"])
        XCTAssertTrue(companionErrorText("memory_conflict").contains("Your draft is still here"))
    }
}

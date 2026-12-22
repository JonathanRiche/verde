import XCTest
@testable import VerdeApp

/// Memory saves name the version the draft started from; a changed draft only goes away on purpose.
@MainActor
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

    // MARK: The editor's draft

    /// A draft of SOUL whose host answers saves with `codes` (nil: saved) and shows `shown` after a read.
    @MainActor private final class Host {
        var codes: [String?] = []
        var shown = CompanionMemoryFile(file: "soul", title: "Soul", body: "calm", fingerprint: "s1")
        var writes: [(fingerprint: String, text: String)] = []
        var refreshes = 0

        func draft() -> CompanionMemoryDraft {
            CompanionMemoryDraft(file: shown, step: .milliseconds(5), write: { base, text in
                self.writes.append((base.fingerprint, text))
                return self.codes.isEmpty ? nil : self.codes.removeFirst()
            }, refresh: {
                self.refreshes += 1
                return nil
            }, current: { self.shown })
        }
    }

    func testCancelAsksOnlyAboutChangedText() {
        let draft = Host().draft()
        XCTAssertFalse(draft.unsaved, "unchanged: Cancel closes straight away")
        XCTAssertFalse(draft.canSave)
        draft.text = "calm and kind"
        XCTAssertTrue(draft.unsaved, "changed: Cancel asks first and a swipe can't close it")
        XCTAssertTrue(draft.canSave)
        draft.text = "calm"
        XCTAssertFalse(draft.unsaved, "typed back to the original: nothing to lose")
    }

    func testSaveClosesAndRefreshes() async {
        let host = Host()
        let draft = host.draft()
        draft.text = "calm and kind"
        let saved = await draft.save()
        XCTAssertTrue(saved)
        XCTAssertEqual(host.writes.map(\.fingerprint), ["s1"])
        XCTAssertEqual(host.writes.map(\.text), ["calm and kind"])
        XCTAssertEqual(host.refreshes, 1)
        XCTAssertNil(draft.error)
        XCTAssertFalse(draft.saving)
    }

    func testConflictKeepsTheDraftUntilReloadThenCancelDoesNotAsk() async {
        let host = Host()
        host.codes = ["memory_conflict"]
        let draft = host.draft()
        draft.text = "calm and kind"
        let saved = await draft.save()
        XCTAssertFalse(saved, "the editor stays open")
        XCTAssertTrue(draft.conflict)
        XCTAssertEqual(draft.error, companionErrorText("memory_conflict"))
        XCTAssertEqual(draft.text, "calm and kind", "the draft is still here")
        XCTAssertTrue(draft.unsaved, "Cancel still asks")

        // The companion wrote SOUL meanwhile; Reload shows that and drops the draft.
        host.shown = CompanionMemoryFile(file: "soul", title: "Soul", body: "calm, curious", fingerprint: "s2")
        await draft.reload()
        XCTAssertEqual(draft.text, "calm, curious")
        XCTAssertEqual(draft.base.fingerprint, "s2")
        XCTAssertFalse(draft.conflict)
        XCTAssertNil(draft.error)
        XCTAssertFalse(draft.unsaved, "after Reload, Cancel closes without asking again")

        // A save from here names the version it reloaded.
        draft.text = "calm, curious, kind"
        _ = await draft.save()
        XCTAssertEqual(host.writes.map(\.fingerprint), ["s1", "s2"])
    }

    func testTooLargeCannotBeSaved() {
        let draft = Host().draft()
        draft.text = String(repeating: "a", count: CompanionMemoryDraft.limit + 1)
        XCTAssertTrue(draft.unsaved)
        XCTAssertFalse(draft.canSave)
    }
}

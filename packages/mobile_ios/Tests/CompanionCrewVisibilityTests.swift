import XCTest
@testable import VerdeApp

final class CompanionCrewVisibilityTests: XCTestCase {
    func testDecodesCompanionCrewSummaryAndLinks() throws {
        let json = """
        {
          "workspace_id": "verde-companions",
          "thread_id": "t-main",
          "links": [
            {
              "link_id": "l-1",
              "workspace_id": "ws-1",
              "local_thread_id": "th-1",
              "title": "Fix iOS build",
              "provider": "claude",
              "status": "waiting_approval",
              "status_label": "Needs you",
              "needs_you": true,
              "started_at_ms": 1700000000000,
              "updated_at_ms": 1700000030000,
              "hidden": false
            },
            {
              "link_id": "l-2",
              "workspace_id": "ws-2",
              "local_thread_id": "th-2",
              "title": "Run tests",
              "provider": "codex",
              "status": "running",
              "status_label": "Working",
              "needs_you": false,
              "started_at_ms": 1700000010000,
              "updated_at_ms": 1700000020000,
              "hidden": false
            }
          ],
          "summary": {
            "working_count": 4,
            "needs_you_count": 1,
            "blocked_count": 0,
            "done_count": 2,
            "active_count": 5,
            "avatar_ring": "needs_you",
            "label": "4 crews working · 1 needs you"
          },
          "loaded": true,
          "loading": false
        }
        """
        let decoded = try JSONDecoder().decode(CompanionCrew.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.summary.working_count, 4)
        XCTAssertEqual(decoded.summary.needs_you_count, 1)
        XCTAssertEqual(decoded.summary.active_count, 5)
        XCTAssertEqual(decoded.summary.avatar_ring, .needs_you)
        XCTAssertEqual(decoded.summary.label, "4 crews working · 1 needs you")
        XCTAssertFalse(decoded.summary.label.contains("\u{2014}"))
        XCTAssertEqual(decoded.links.count, 2)
        XCTAssertEqual(decoded.links[0].status_label, "Needs you")
        XCTAssertTrue(decoded.links[0].needs_you)
        XCTAssertEqual(decoded.links[0].started_at_ms, 1700000000000)
        XCTAssertEqual(decoded.links[1].provider, "codex")
        XCTAssertTrue(decoded.links[1].isActive)

        // CompanionViewState.Crew decodes the same payload with summary and CrewLink fields.
        let stateCrew = try JSONDecoder().decode(CompanionViewState.Crew.self, from: Data(json.utf8))
        XCTAssertEqual(stateCrew.summary, decoded.summary)
        XCTAssertEqual(stateCrew.links.count, 2)
        XCTAssertEqual(stateCrew.links[0].displayStatusLabel, "Needs you")
        XCTAssertTrue(stateCrew.links[0].isNeedsYou)
        XCTAssertEqual(stateCrew.links[0].started_at_ms, 1700000000000)
    }

    func testCrewStripVisibilityAndLabel() {
        let activeSummary = CompanionCrewSummary(
            working_count: 4,
            needs_you_count: 1,
            blocked_count: 0,
            done_count: 0,
            active_count: 5,
            avatar_ring: .needs_you,
            label: "4 crews working · 1 needs you"
        )
        XCTAssertTrue(shouldShowCompanionCrewStrip(activeSummary))
        XCTAssertEqual(crewStripLabel(activeSummary), "4 crews working · 1 needs you")
        XCTAssertFalse(crewStripLabel(activeSummary).contains("\u{2014}"))

        let idleSummary = CompanionCrewSummary(
            working_count: 0,
            needs_you_count: 0,
            blocked_count: 0,
            done_count: 3,
            active_count: 0,
            avatar_ring: .none,
            label: ""
        )
        XCTAssertFalse(shouldShowCompanionCrewStrip(idleSummary))
        XCTAssertEqual(crewStripLabel(idleSummary), "")

        // Fallback label if active_count > 0 with empty label has no em-dashes.
        let fallbackWorking = CompanionCrewSummary(working_count: 2, active_count: 2, avatar_ring: .working, label: "")
        XCTAssertEqual(crewStripLabel(fallbackWorking), "2 crews working")
        XCTAssertFalse(crewStripLabel(fallbackWorking).contains("\u{2014}"))

        let fallbackNeedsYou = CompanionCrewSummary(needs_you_count: 1, active_count: 1, avatar_ring: .needs_you, label: "")
        XCTAssertEqual(crewStripLabel(fallbackNeedsYou), "1 crew needs you")
        XCTAssertFalse(crewStripLabel(fallbackNeedsYou).contains("\u{2014}"))
    }

    func testCrewStripAvatarsAndRowOrdering() {
        let links = [
            CrewLink(link_id: "done", workspace_id: "w1", local_thread_id: "t-done", title: "Finished", provider: "claude", status: "completed", updated_at_ms: 500),
            CrewLink(link_id: "run", workspace_id: "w1", local_thread_id: "t-run", title: "Running", provider: "codex", status: "running", updated_at_ms: 400),
            CrewLink(link_id: "blk", workspace_id: "w1", local_thread_id: "t-blk", title: "Blocked", provider: "opencode", status: "blocked", updated_at_ms: 300),
            CrewLink(link_id: "need", workspace_id: "w1", local_thread_id: "t-need", title: "Approve", provider: "claude", status: "waiting_approval", needs_you: true, updated_at_ms: 200),
            CrewLink(link_id: "hid", workspace_id: "w1", local_thread_id: "t-hid", title: "Hidden", provider: "claude", status: "running", updated_at_ms: 900, hidden: true),
        ]

        let avatars = crewStripAvatars(links)
        XCTAssertEqual(avatars.map(\.id), ["crew:need", "crew:run", "crew:blk"])
        XCTAssertEqual(avatars.map(\.warning), [true, false, false])
        XCTAssertEqual(avatars.map(\.provider), ["claude", "codex", "opencode"])

        let rows = crewStripRows(links)
        XCTAssertEqual(rows.map(\.link_id), ["need", "blk", "run", "done"])
    }

    func testAvatarRingStateResolutionFromCompanionAndIndex() throws {
        let companionJSON = """
        {
          "loaded": true,
          "supported": true,
          "revision": 3,
          "active_id": "comp-a",
          "companions": [
            {"id": "comp-a", "name": "Juniper", "thread_id": "th-a", "workspace_id": "ws-c"},
            {"id": "comp-b", "name": "Otto", "thread_id": "th-b", "workspace_id": "ws-c"}
          ],
          "crew": {
            "workspace_id": "ws-c",
            "thread_id": "th-a",
            "links": [],
            "summary": {
              "working_count": 2,
              "needs_you_count": 0,
              "blocked_count": 0,
              "done_count": 0,
              "active_count": 2,
              "avatar_ring": "working",
              "label": "2 crews working"
            },
            "loaded": true,
            "loading": false
          }
        }
        """
        let indexJSON = """
        {
          "loaded": true,
          "loading": false,
          "crew": [],
          "summaries": [
            {
              "companion_id": "comp-a",
              "summary": {
                "working_count": 2,
                "active_count": 2,
                "avatar_ring": "working",
                "label": "2 crews working"
              }
            },
            {
              "companion_id": "comp-b",
              "summary": {
                "working_count": 0,
                "needs_you_count": 1,
                "active_count": 1,
                "avatar_ring": "needs_you",
                "label": "1 crew needs you"
              }
            }
          ]
        }
        """
        let companionView = try JSONDecoder().decode(CompanionViewState.self, from: Data(companionJSON.utf8))
        let crewIndexView = try JSONDecoder().decode(CompanionCrewIndexView.self, from: Data(indexJSON.utf8))

        let summaryA = resolveCompanionCrewSummary(companionID: "comp-a", companionView: companionView, crewIndexView: crewIndexView)
        XCTAssertEqual(summaryA.avatar_ring, .working)
        XCTAssertEqual(companionAvatarRingVisual(summaryA.avatar_ring), .working)
        XCTAssertTrue(companionAvatarRingAnimates(summaryA.avatar_ring, reduceMotion: false))
        XCTAssertFalse(companionAvatarRingAnimates(summaryA.avatar_ring, reduceMotion: true))
        XCTAssertNotNil(companionAvatarRingColor(summaryA.avatar_ring))

        let summaryB = resolveCompanionCrewSummary(companionID: "comp-b", companionView: companionView, crewIndexView: crewIndexView)
        XCTAssertEqual(summaryB.avatar_ring, .needs_you)
        XCTAssertEqual(companionAvatarRingVisual(summaryB.avatar_ring), .needsYou)
        XCTAssertFalse(companionAvatarRingAnimates(summaryB.avatar_ring, reduceMotion: false))
        XCTAssertNotNil(companionAvatarRingColor(summaryB.avatar_ring))

        let summaryUnknown = resolveCompanionCrewSummary(companionID: "comp-c", companionView: companionView, crewIndexView: crewIndexView)
        XCTAssertEqual(summaryUnknown.avatar_ring, .none)
        XCTAssertEqual(companionAvatarRingVisual(summaryUnknown.avatar_ring), .none)
        XCTAssertFalse(companionAvatarRingAnimates(summaryUnknown.avatar_ring, reduceMotion: false))
        XCTAssertNil(companionAvatarRingColor(summaryUnknown.avatar_ring))
    }

    func testCrewElapsedTimeAndStatusFormatting() {
        let now: Int64 = 1_700_000_125_000
        let started: Int64 = 1_700_000_000_000
        let updated: Int64 = 1_700_000_065_000

        // Active crew with started_at_ms > 0 shows ticking agentTime.
        XCTAssertEqual(crewTimeText(active: true, startedAtMs: started, updatedAtMs: updated, nowMs: now), "2:05")
        // Active crew without started_at_ms falls back to agoLabel.
        XCTAssertEqual(crewTimeText(active: true, startedAtMs: 0, updatedAtMs: updated, nowMs: now), agoLabel(updated, now))
        // Completed crew uses agoLabel.
        XCTAssertEqual(crewTimeText(active: false, startedAtMs: started, updatedAtMs: updated, nowMs: now), agoLabel(updated, now))
        // Missing timestamps return nil.
        XCTAssertNil(crewTimeText(active: false, startedAtMs: 0, updatedAtMs: 0, nowMs: now))

        // Status labels match client_core and never include em-dashes.
        let statuses: [(String, String)] = [
            ("running", "Working"),
            ("sending", "Working"),
            ("accepted", "Working"),
            ("waiting_approval", "Needs you"),
            ("blocked", "Blocked"),
            ("completed", "Done"),
            ("failed", "Failed"),
            ("aborted", "Stopped"),
            ("interrupted", "Interrupted"),
            ("idle", "Idle"),
        ]
        for (raw, expected) in statuses {
            let label = crewStatusLabel(for: raw)
            XCTAssertEqual(label, expected)
            XCTAssertFalse(label.contains("\u{2014}"))
        }
    }
}

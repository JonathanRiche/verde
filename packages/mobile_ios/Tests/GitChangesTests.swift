import XCTest
@testable import VerdeApp

@MainActor
final class GitChangesTests: XCTestCase {
    @MainActor private final class Fake {
        var events: [Event] = []
        var view = GitReviewView()
        var receiptState = "succeeded"
        var status = GitStatusView()
        var summary = GitSummary(workspace_id: "w")
        var receiptError: LocalError?
        var pullRequest: GitPrView?
        var unavailable = false
        func query(_ selector: String) throws -> Data {
            if selector == "git_pull_request" { return try JSONEncoder().encode(GitPrQuery(api_version: 1, revision: "1", data: pullRequest, error: nil)) }
            if selector == "operations" {
                let items = try events.compactMap { event -> CoreOperation? in
                    let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(event)) as? [String: Any]
                    return (object?["intent_id"] as? String).map { CoreOperation(intent_id: $0, state: self.receiptState, error: self.receiptError) }
                }
                return try JSONEncoder().encode(OperationsQuery(api_version: 1, revision: "1", data: OperationsView(items: items), error: nil))
            }
            if selector == "git_review" { return try JSONEncoder().encode(GitReviewQuery(api_version: 1, revision: "1", data: view, error: nil)) }
            if selector == "git_status" { return try JSONEncoder().encode(GitStatusQuery(api_version: 1, revision: "1", data: status, error: nil)) }
            return try JSONEncoder().encode(GitSummaryQuery(api_version: 1, revision: "1", data: summary, error: nil))
        }
        func model() -> GitChangesModel {
            GitChangesModel(workspace: "w", thread: "t", send: {
                if self.unavailable { throw CoreBridgeError.closed }
                self.events.append($0)
            }, query: { try self.query($0) })
        }
    }
    private func review(ownership: String = "mine", branch: String = "main") -> GitReviewView {
        let file = GitReviewFile(path: "a.swift", status: "modified", ownership: ownership, additions: 2, deletions: 1, binary: false, hunk_selectable: true, preview_truncated: false, hunks: [GitReviewHunk(index: 0, header: "@@ -1 +1 @@", text: "fixture")])
        return GitReviewView(state: "loaded", can_commit: true, review: GitReviewResult(review_id: "r", workspace_id: "w", local_thread_id: "t", turn_running: false, default_action: "commit", repos: [GitReviewRepo(root: "/repo", name: "repo", branch: branch, is_default_branch: branch == "main", files: [file])]), message_state: "ready", message: GitCommitMessageResult(message: "Fixture subject", branch: "feature/fixture", provider: "codex", model: "fixture"))
    }

    func testBlankCommitWaitsForFreshMessageThenCommitsOnce() async {
        let fake = Fake(); let model = fake.model()
        fake.view = review(ownership: "shared")
        await model.receive(fake.view)
        model.toggleFile(GitFileKey(root: "/repo", path: "a.swift"))
        XCTAssertEqual(model.generated, "")
        fake.receiptState = "pending"
        await model.commit()
        XCTAssertFalse(fake.events.contains { if case .git_commit = $0 { return true }; return false })
        fake.receiptState = "succeeded"
        fake.view.message?.message = "Fresh selected changes"
        await model.refresh()
        let commits = fake.events.compactMap { if case .git_commit(let e) = $0 { return e }; return nil }
        XCTAssertEqual(commits.count, 1)
        XCTAssertEqual(commits.first?.message, "Fresh selected changes")
    }

    func testFailedGenerationCannotCommitAnOldSuggestion() async {
        let fake = Fake(); let model = fake.model()
        fake.view = review()
        await model.receive(fake.view)
        fake.receiptState = "failed"
        fake.receiptError = LocalError(domain: "git", code: "unavailable", message: "Generation failed", retryable: true)
        await model.generate()
        await model.commit()
        XCTAssertFalse(fake.events.contains { if case .git_commit = $0 { return true }; return false })
    }

    func testAMessageThatCouldNotBeAskedForCanBeAskedForAgain() async {
        let fake = Fake(); let model = fake.model()
        fake.view = review(); fake.view.message_state = "idle"; fake.view.message = nil
        fake.unavailable = true
        await model.receive(fake.view)
        await model.commit()
        XCTAssertFalse(model.busy, "Writing message… must end")
        XCTAssertTrue(model.canSubmit)
        fake.unavailable = false
        fake.view = review()
        await model.commit()
        XCTAssertEqual(fake.events.filter { if case .git_message_generate = $0 { return true }; return false }.count, 1)
    }

    func testHeaderCommitSelectsOnlyMineWholeAndReportsOmissions() async throws {
        let fake = Fake(); let model = fake.model()
        fake.view = review()
        var other = try XCTUnwrap(fake.view.review?.repos[0].files[0])
        other.path = "shared.swift"; other.ownership = "shared"
        fake.view.review?.repos[0].files.append(other)
        other.path = "personal.swift"; other.ownership = "unassigned"
        fake.view.review?.repos[0].files.append(other)
        await model.begin(push: false, quick: true)
        let event = try XCTUnwrap(fake.events.compactMap { if case .git_commit(let e) = $0 { return e }; return nil }.first)
        XCTAssertFalse(model.sheet); XCTAssertFalse(model.confirmMain)
        XCTAssertFalse(event.push)
        XCTAssertEqual(event.selections[0].files.map(\.path), ["a.swift"])
        XCTAssertNil(event.selections[0].files[0].hunks)
        fake.view.result = GitCommitResult(workspace_id: "w", local_thread_id: "t", files: 1,
            repos: [GitRepoCommit(root: "/repo", commit: "abc1234", short_commit: "abc1234", subject: "Fixture", files: 1, push: "not_requested")])
        await model.refresh()
        XCTAssertTrue(model.toast?.detail.hasPrefix("1 file left out (shared/unclear) — use Commit… to review them") == true)
    }
    func testHeaderPushChecksOnlyReposWithMineFilesForDefaultBranch() async throws {
        let fake = Fake(); let model = fake.model()
        fake.view = review(branch: "feature/test")
        var otherRepo = try XCTUnwrap(fake.view.review?.repos[0])
        otherRepo.root = "/other"; otherRepo.branch = "main"; otherRepo.is_default_branch = true
        otherRepo.files[0].ownership = "unclear"
        fake.view.review?.repos.append(otherRepo)
        await model.begin(push: true, quick: true)
        XCTAssertFalse(model.confirmMain); XCTAssertFalse(model.sheet)
        let event = try XCTUnwrap(fake.events.compactMap { if case .git_commit(let e) = $0 { return e }; return nil }.first)
        XCTAssertTrue(event.push)
        XCTAssertEqual(event.selections.count, 1)
        XCTAssertEqual(event.selections[0].root, "/repo")
    }

    func testDefaultBranchMineWithSharedFilesConfirmsAndPluralizesOmissions() async throws {
        let fake = Fake(); let model = fake.model()
        fake.view = review()
        var other = try XCTUnwrap(fake.view.review?.repos[0].files[0])
        other.path = "shared.swift"; other.ownership = "shared"
        fake.view.review?.repos[0].files.append(other)
        other.path = "unclear.swift"; other.ownership = "unclear"
        fake.view.review?.repos[0].files.append(other)
        await model.begin(push: true, quick: true)
        XCTAssertTrue(model.confirmMain); XCTAssertFalse(model.sheet)
        XCTAssertFalse(fake.events.contains { if case .git_commit = $0 { return true }; return false })
        await model.commit(push: true)
        fake.view.result = GitCommitResult(workspace_id: "w", local_thread_id: "t", files: 1,
            repos: [GitRepoCommit(root: "/repo", commit: "abc1234", short_commit: "abc1234", subject: "Fixture", files: 1, push: "pushed")])
        await model.refresh()
        XCTAssertTrue(model.toast?.detail.hasPrefix("2 files left out (shared/unclear) — use Commit… to review them") == true)
    }

    func testUnassignedFilesStartUntickedAndMonitorCannotCommit() async {
        let fake = Fake(); let model = fake.model()
        var view = review(ownership: "unassigned"); view.can_commit = false
        await model.receive(view)
        XCTAssertEqual(model.count, 0)
        model.selected.insert(GitFileKey(root: "/repo", path: "a.swift"))
        XCTAssertFalse(model.canSubmit)
        await model.commit()
        XCTAssertFalse(fake.events.contains { if case .git_commit = $0 { return true }; return false })
    }
    func testFeatureBranchQuickActionCommitsOnceAndReportsRejectedPush() async {
        let fake = Fake(); let model = fake.model()
        await model.begin(push: true, quick: true)
        fake.view = review(branch: "feature/test")
        await model.receive(fake.view)
        await model.receive(fake.view)
        XCTAssertEqual(fake.events.filter { if case .git_commit = $0 { return true }; return false }.count, 1)
        var result = fake.view
        result.result = GitCommitResult(workspace_id: "w", local_thread_id: "t", files: 1, repos: [GitRepoCommit(root: "/repo", commit: "abcdefg", short_commit: "abcdefg", subject: "Fixture", files: 1, push: "rejected")])
        await model.receive(result)
        XCTAssertEqual(model.rejectedRoots, ["/repo"])
        XCTAssertTrue(model.notice?.contains("abcdefg") == true)
        XCTAssertFalse(model.notice?.contains("· pushed") == true)
    }
    func testUncertainReceiptNeverCreatesAnotherCommit() async {
        let fake = Fake(); let model = fake.model()
        await model.receive(review())
        fake.receiptState = "uncertain"
        await model.commit()
        await model.refresh()
        XCTAssertEqual(fake.events.filter { if case .git_commit = $0 { return true }; return false }.count, 1)
        XCTAssertEqual(model.notice, "Checking original operation…")
    }

    func testHunkSelectionAndPendingMutationGuard() async {
        let fake = Fake(); let model = fake.model()
        await model.receive(review())
        let key = GitFileKey(root: "/repo", path: "a.swift")
        model.hunks[key] = [0]
        XCTAssertEqual(model.selections.first?.files.first?.hunks, [0])
        var pending = review(); pending.mutation_state = "pending"
        await model.receive(pending)
        await model.commit()
        XCTAssertFalse(fake.events.contains { if case .git_commit = $0 { return true }; return false })
    }

    // MARK: Create pull request (mirrors Android's PullRequestTest)

    private func prView(_ state: String = "ready", suggestion: String, revision: UInt32, explicit: Bool = false) -> GitPrView {
        GitPrView(state: state, workspace_id: "w", thread_id: "t", suggestion: suggestion, suggestion_revision: revision, suggestion_explicit: explicit)
    }

    func testModelTextReplacesTheFieldUnlessTheUserEditedIt() {
        var draft = adoptPrSuggestion(GitPrDraft(), prView(suggestion: "Feature x\n\n- a", revision: 1))
        XCTAssertEqual(draft.text, "Feature x\n\n- a")
        draft = adoptPrSuggestion(draft, prView(suggestion: "Add dark mode", revision: 2))
        XCTAssertEqual(draft.text, "Add dark mode")
        // Edited: the next suggestion does not overwrite it, and is not re-applied later.
        draft.text = "My title"
        draft = adoptPrSuggestion(draft, prView(suggestion: "Other", revision: 3))
        XCTAssertEqual(draft.text, "My title")
        XCTAssertEqual(draft.revision, 3)
        XCTAssertEqual(adoptPrSuggestion(draft, prView(suggestion: "Other", revision: 3)), draft)
        // An explicit regenerate replaces edits.
        XCTAssertEqual(adoptPrSuggestion(draft, prView(suggestion: "Fresh", revision: 4, explicit: true)).text, "Fresh")
        // Not while preparing or after the result.
        XCTAssertEqual(adoptPrSuggestion(draft, prView("created", suggestion: "x", revision: 9)), draft)
    }

    func testPrSummaryShowsTheThreeNewestSubjects() {
        XCTAssertEqual(prSubjectLines(["a", "b"]), ["• a", "• b"])
        XCTAssertEqual(prSubjectLines(["a", "b", "c", "d", "e"]), ["… 2 earlier · c", "• d", "• e"])
    }

    private func pushedStatus(url: String? = nil) -> GitStatusView {
        GitStatusView(can_commit: true, status: GitStatusResult(workspace_id: "w", local_thread_id: "t", repos: [
            GitRepoStatus(root: "/repo", name: "repo", branch: "feature/x", upstream: "origin/feature/x", has_remote: true, github: true, ahead_of_default: 2),
        ]), pull_request_root: "/repo", pull_request_url: url)
    }

    func testPrIntentsOfferAndSheetFollowTheCoreView() async throws {
        let fake = Fake(); let model = fake.model()
        fake.status = pushedStatus()
        await model.refresh()
        XCTAssertEqual(model.prOffer, GitPrOffer(root: "/repo"))
        XCTAssertTrue(model.prPrimary)
        XCTAssertEqual(model.label, "Create PR")

        fake.pullRequest = prView(suggestion: "Feature x", revision: 1)
        fake.pullRequest?.can_create = true
        await model.openPullRequest("/repo")
        XCTAssertTrue(model.prSheet)
        XCTAssertEqual(model.prDraft.text, "Feature x")
        model.prDraft.text = "Title\n\nBody"
        await model.prCreate(draft: true)
        await model.prRegenerate()
        await model.closePullRequest()
        XCTAssertFalse(model.prSheet)

        let sent = fake.events
        guard case .git_pr_prepare(let prepare) = sent[0] else { return XCTFail("prepare first") }
        XCTAssertEqual(prepare.root, "/repo")
        XCTAssertEqual(prepare.workspace_id, "w")
        XCTAssertEqual(prepare.thread_id, "t")
        guard case .git_pr_create(let create) = sent[1] else { return XCTFail("create second") }
        XCTAssertEqual(create.text, "Title\n\nBody")
        XCTAssertTrue(create.draft)
        guard case .git_pr_message = sent[2] else { return XCTFail("message third") }
        guard case .git_pr_close = sent[3] else { return XCTFail("close last") }

        // A known pull request is opened, not created; another chat's flow is not this chat's.
        fake.status = pushedStatus(url: "https://github.com/o/r/pull/3")
        fake.pullRequest?.thread_id = "other"
        await model.refresh()
        XCTAssertEqual(model.prOffer?.url, "https://github.com/o/r/pull/3")
        XCTAssertEqual(model.label, "Open PR")
        XCTAssertNil(model.pullRequest)
        XCTAssertNotNil(pullRequestURL("https://github.com/o/r/pull/3"))
        XCTAssertNil(pullRequestURL("javascript:alert(1)"))
    }

    func testCreatingBlocksClosingAndAViewOnlyDeviceGetsNoOffer() async {
        let fake = Fake(); let model = fake.model()
        fake.status = pushedStatus()
        fake.pullRequest = prView("creating", suggestion: "x", revision: 1)
        await model.refresh()
        model.prSheet = true
        await model.closePullRequest()
        XCTAssertTrue(model.prSheet)
        XCTAssertFalse(fake.events.contains { if case .git_pr_close = $0 { return true }; return false })

        fake.status.can_commit = false
        await model.refresh()
        XCTAssertNil(model.prOffer)
    }

    func testPushToAGitHubBranchOffersCreatePrOnTheToast() async throws {
        let fake = Fake(); let model = fake.model()
        fake.status = pushedStatus()
        fake.status.status?.repos[0].ahead = 1
        await model.refresh()
        XCTAssertFalse(model.prPrimary)
        fake.view.pull_push_result = GitPullPushResult(root: "/repo", push: "pushed")
        fake.view.pull_request_root = "/repo"
        await model.push()
        XCTAssertEqual(model.toast?.phase, .success)
        XCTAssertEqual(model.toast?.prRoot, "/repo")
    }
}

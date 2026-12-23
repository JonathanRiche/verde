import SwiftUI
import XCTest
@testable import VerdeApp

private typealias MentionLinkKey = AttributeScopes.FoundationAttributes.LinkAttribute

final class MentionTests: XCTestCase {
    func testCoreMentionSearchExpandAndParse() throws {
        let request = MentionSearchRequest(
            query: "mo",
            active_host_id: "host-local",
            active_host_runtime_id: "rt_local",
            active_workspace_id: "ws_1",
            active_thread_id: "th_current",
            show_host_labels: true,
            limit: 16,
            companions: [
                MentionCompanionCandidate(
                    id: "cmp_1",
                    title: "Moss",
                    workspace_id: companionsWorkspaceID,
                    thread_id: "ct_1",
                    host_id: "host-mac",
                    host_runtime_id: "rt_mac",
                    host_label: "Mac mini",
                    look: "sprout",
                    last_active_ms: 500,
                    online: true
                ),
            ],
            chats: [
                MentionChatCandidate(
                    workspace_id: "ws_1",
                    workspace_label: "verde",
                    thread_id: "th_1",
                    title: "Mobile fixes",
                    host_id: "host-local",
                    host_runtime_id: "rt_local",
                    host_label: "Linux",
                    last_active_ms: 900,
                    archived: false,
                    committed: true
                ),
            ],
            files: [
                MentionFileCandidate(
                    path: "src/model.zig",
                    relative_path: "src/model.zig",
                    file_name: "model.zig",
                    score: 0
                ),
            ]
        )

        let items = ComposerMentions.search(request)
        XCTAssertEqual(items.map(\.kind), [.companion, .chat, .file])

        let companion = items[0]
        XCTAssertEqual(companion.title, "Moss")
        XCTAssertEqual(companion.subtitle, "Mac mini")
        XCTAssertEqual(companion.host, "rt_mac")
        XCTAssertEqual(companion.placeholder, "@Moss")

        let chat = items[1]
        XCTAssertEqual(chat.title, "Mobile fixes")
        XCTAssertNil(chat.host, "same-host chat omits host token")
        XCTAssertEqual(chat.placeholder, "@Mobile fixes")

        let file = items[2]
        XCTAssertEqual(file.title, "model.zig")
        XCTAssertEqual(file.path, "src/model.zig")

        let companionRef = try XCTUnwrap(ComposerMentions.ref(from: companion))
        let chatRef = try XCTUnwrap(ComposerMentions.ref(from: chat))
        XCTAssertNil(ComposerMentions.ref(from: file))

        let expanded = ComposerMentions.expand(
            draft: "Ask @Moss about @Mobile fixes please",
            chips: [
                MentionDraftChip(placeholder: companion.placeholder, ref: companionRef),
                MentionDraftChip(placeholder: chat.placeholder, ref: chatRef),
            ]
        )
        XCTAssertTrue(expanded.contains("@[Moss](companion:cmp_1?workspace_id=verde-companions&local_thread_id=ct_1&host=rt_mac)"))
        XCTAssertTrue(expanded.contains("@[Mobile fixes](chat:ws_1/th_1)"))

        let parsed = ComposerMentions.parse(expanded)
        XCTAssertEqual(parsed.count, 2)
        XCTAssertEqual(parsed[0].ref, companionRef)
        XCTAssertEqual(parsed[1].ref, chatRef)

        let stripped = ComposerMentions.stripCanonicalMentions(from: expanded)
        XCTAssertFalse(stripped.contains("Moss"))
        XCTAssertFalse(stripped.contains("Mobile fixes"))
        XCTAssertTrue(stripped.contains("Ask "))
    }

    func testDetectMentionTriggerMatchesCoreRules() {
        let bare = detectMentionTrigger("@", caretUTF16: 1)
        XCTAssertEqual(bare?.query, "")
        XCTAssertEqual(bare?.range, NSRange(location: 0, length: 1))

        let start = detectMentionTrigger("@moss", caretUTF16: 5)
        XCTAssertEqual(start?.query, "moss")
        XCTAssertEqual(start?.range, NSRange(location: 0, length: 5))

        let mid = detectMentionTrigger("Ask @fix about it", caretUTF16: 8)
        XCTAssertEqual(mid?.query, "fix")
        XCTAssertEqual(mid?.range, NSRange(location: 4, length: 4))

        let parens = detectMentionTrigger("Check (@moss", caretUTF16: 12)
        XCTAssertEqual(parens?.query, "moss")
        XCTAssertEqual(parens?.range, NSRange(location: 7, length: 5))

        let emoji = "Hi 👋 @src/ui"
        let emojiCaret = (emoji as NSString).length
        let emojiToken = detectMentionTrigger(emoji, caretUTF16: emojiCaret)
        XCTAssertEqual(emojiToken?.query, "src/ui")
        XCTAssertEqual(emojiToken?.range.location, ("Hi 👋 " as NSString).length)

        XCTAssertNil(detectMentionTrigger("user@email.com", caretUTF16: 14))
        XCTAssertNil(detectMentionTrigger("@[Moss](companion:cmp_1)", caretUTF16: 24))
        XCTAssertNil(detectMentionTrigger("Ask @ ", caretUTF16: 6))
        XCTAssertNil(detectMentionTrigger("", caretUTF16: 0))
    }

    func testMentionURLRoundTrip() throws {
        let cases: [MentionRef] = [
            MentionRef(
                kind: .companion,
                title: "Moss",
                companion_id: "cmp_1",
                workspace_id: companionsWorkspaceID,
                thread_id: "ct_1",
                host: nil
            ),
            MentionRef(
                kind: .companion,
                title: "Moss & Sprout",
                companion_id: "cmp_remote",
                workspace_id: companionsWorkspaceID,
                thread_id: "ct_remote",
                host: "rt_mac_mini"
            ),
            MentionRef(
                kind: .chat,
                title: "Fix pins",
                companion_id: nil,
                workspace_id: "ws_1",
                thread_id: "th_1",
                host: nil
            ),
            MentionRef(
                kind: .chat,
                title: "Release 2.0 / iOS",
                companion_id: nil,
                workspace_id: "ws_remote",
                thread_id: "th_remote",
                host: "Mac mini"
            ),
        ]

        for expected in cases {
            let url = try XCTUnwrap(mentionURL(expected))
            XCTAssertEqual(url.scheme, mentionScheme)
            let decoded = try XCTUnwrap(mention(from: url))
            XCTAssertEqual(decoded, expected)
        }

        XCTAssertNil(mention(from: try XCTUnwrap(URL(string: "https://example.com"))))
        XCTAssertNil(mention(from: try XCTUnwrap(URL(string: "verde-mention://chat?workspace_id=ws_1"))))
        XCTAssertNil(mention(from: try XCTUnwrap(URL(string: "verde-mention://companion?title=Empty"))))
    }

    func testMarkdownMentionNodeBecomesClickableLink() throws {
        let directRef = MentionRef(
            kind: .companion,
            title: "Moss",
            companion_id: "cmp_1",
            workspace_id: companionsWorkspaceID,
            thread_id: "ct_1",
            host: "rt_mac"
        )
        let node = MarkdownNode(
            kind: "paragraph",
            start: 0,
            end: 10,
            children: [
                MarkdownNode(kind: "text", start: 0, end: 4, text: "Ask "),
                MarkdownNode(kind: "link", start: 4, end: 10, text: "@Moss", mention: directRef),
            ]
        )
        let blocks = markdownBlocks([node])
        guard case .paragraph(let attributed) = blocks.first else {
            return XCTFail("expected paragraph")
        }
        XCTAssertEqual(String(attributed.characters), "Ask @Moss")
        let links = attributed.runs.compactMap { $0[MentionLinkKey.self] }
        XCTAssertEqual(links.count, 1)
        XCTAssertEqual(links.first?.scheme, mentionScheme)
        XCTAssertEqual(links.first.flatMap(mention(from:)), directRef)

        // End-to-end through `client_core`'s real markdown AST renderer.
        let source = "Ask @[Moss](companion:cmp_1?workspace_id=verde-companions&local_thread_id=ct_1&host=rt_mac) about @[Fix pins](chat:ws_1/th_1)."
        let selectorData = try JSONSerialization.data(withJSONObject: ["utility": "markdown", "text": source], options: [.withoutEscapingSlashes])
        let replyData = try NativeHostCore.renderQuery(String(decoding: selectorData, as: UTF8.self))
        let markdownNodes = try XCTUnwrap(try JSONDecoder().decode(MarkdownQuery.self, from: replyData).data?.nodes)
        let renderedBlocks = markdownBlocks(markdownNodes)
        XCTAssertEqual(markdownPlainText(renderedBlocks), "Ask @Moss about @Fix pins.")
        guard case .paragraph(let renderedParagraph) = renderedBlocks.first else {
            return XCTFail("expected rendered paragraph")
        }
        let parsedMentions = renderedParagraph.runs.compactMap { $0[MentionLinkKey.self] }.compactMap(mention(from:))
        XCTAssertEqual(parsedMentions.count, 2)
        XCTAssertEqual(parsedMentions[0], directRef)
        XCTAssertEqual(parsedMentions[1], MentionRef(
            kind: .chat,
            title: "Fix pins",
            companion_id: nil,
            workspace_id: "ws_1",
            thread_id: "th_1",
            host: nil
        ))
    }

    func testResolveMentionHost() {
        let hosts = [
            MentionHostTarget(hostID: "host-linux", runtimeID: "rt_linux", label: "Linux"),
            MentionHostTarget(hostID: "host-mac", runtimeID: "rt_mac", label: "Mac mini"),
        ]

        XCTAssertEqual(resolveMentionHost(nil, currentHostID: "host-linux", hosts: hosts), "host-linux")
        XCTAssertEqual(resolveMentionHost("", currentHostID: "host-linux", hosts: hosts), "host-linux")
        XCTAssertEqual(resolveMentionHost("rt_mac", currentHostID: "host-linux", hosts: hosts), "host-mac")
        XCTAssertEqual(resolveMentionHost("host-mac", currentHostID: "host-linux", hosts: hosts), "host-mac")
        XCTAssertEqual(resolveMentionHost("mac mini", currentHostID: "host-linux", hosts: hosts), "host-mac")
        XCTAssertNil(resolveMentionHost("unknown-host", currentHostID: "host-linux", hosts: hosts))
    }

    @MainActor
    func testChatMentionOfAnUnpairedHostExplainsInsteadOfDoingNothing() async throws {
        let harness = ChatHarness()
        try await harness.launch()
        var links: [CompanionLinkHost?] = []
        var opened: [HostRoute] = []
        func tap(_ host: String?) {
            let ref = MentionRef(kind: .chat, title: "Fix pins", workspace_id: "ws_2", thread_id: "th_2", host: host)
            openMentionNavigation(ref, browse: harness.browse, routeHost: "alpha", roster: nil, openCompanionDirect: nil,
                                  openHostRoute: { opened.append($0) }, openLinkedChat: { link, _, _ in links.append(link) },
                                  openRoute: { _ in })
        }
        tap("rt_unpaired")
        XCTAssertEqual(links, [CompanionLinkHost(runtime_id: "rt_unpaired", label: "")])
        XCTAssertTrue(opened.isEmpty)
        XCTAssertEqual(resolveLinkedChat(host: links.first ?? nil, currentHostID: "alpha", hosts: []),
                       .unavailable("It runs on another machine, which isn't paired with this phone."))
        // This host's own chats open as before.
        tap(nil)
        tap("alpha")
        XCTAssertEqual(links.count, 1)
        XCTAssertEqual(opened, Array(repeating: HostRoute(host: "alpha", route: .thread(workspace: "ws_2", thread: "th_2")), count: 2))
        await harness.close()
    }

    @MainActor
    func testComposerModelAcceptsMentionsAndExpandsOnSend() async throws {
        let harness = ChatHarness()
        try await harness.launch()
        let chat = TranscriptModel(browse: harness.browse, workspaceID: chatWS, threadID: chatThread)
        chat.start(); chat.setVisible(true)
        try await waitUntil { chat.composer != nil }
        let model = chat.input
        model.adopt(chat.composer)

        let companionItem = MentionRankedItem(
            kind: .companion,
            title: "Moss",
            subtitle: "Mac mini",
            score: 800,
            companion_id: "cmp_1",
            workspace_id: companionsWorkspaceID,
            thread_id: "ct_1",
            host: "rt_mac",
            host_id: "host-mac",
            host_label: "Mac mini",
            look: "sprout",
            online: true,
            placeholder: "@Moss",
            token: "@[Moss](companion:cmp_1?workspace_id=verde-companions&local_thread_id=ct_1&host=rt_mac)"
        )
        let chatItem = MentionRankedItem(
            kind: .chat,
            title: "Fix pins",
            subtitle: "verde · Mac mini",
            score: 700,
            workspace_id: "ws_2",
            thread_id: "th_2",
            host: "rt_mac",
            host_id: "host-mac",
            host_label: "Mac mini",
            placeholder: "@Fix pins",
            token: "@[Fix pins](chat:ws_2/th_2?host=rt_mac)"
        )
        let fileItem = MentionRankedItem(
            kind: .file,
            title: "main.zig",
            subtitle: "src",
            score: 600,
            path: "src/main.zig",
            relative_path: "src/main.zig",
            placeholder: "@src/main.zig",
            token: "@src/main.zig"
        )

        // 1. Accept companion item -> placeholder + draft chip.
        model.edit("Ask @mo", selection: NSRange(location: 7, length: 0))
        model.acceptMentionItem(companionItem)
        XCTAssertEqual(model.text, "Ask @Moss ")
        XCTAssertEqual(model.draftMentions.count, 1)
        XCTAssertEqual(model.draftMentionSubtitle(at: 0), "Mac mini")

        // 2. Accept chat item -> placeholder + second draft chip.
        let withChatQuery = model.text + "and @fix"
        model.edit(withChatQuery, selection: NSRange(location: (withChatQuery as NSString).length, length: 0))
        model.acceptMentionItem(chatItem)
        XCTAssertEqual(model.text, "Ask @Moss and @Fix pins ")
        XCTAssertEqual(model.draftMentions.count, 2)

        // 3. Accept file item -> plain @path insertion, no extra draft chip.
        let withFileQuery = model.text + "on @ma"
        model.edit(withFileQuery, selection: NSRange(location: (withFileQuery as NSString).length, length: 0))
        model.acceptMentionItem(fileItem)
        XCTAssertEqual(model.text, "Ask @Moss and @Fix pins on @src/main.zig ")
        XCTAssertEqual(model.draftMentions.count, 2)

        // 4. Remove the chat chip before sending; only Moss remains attached.
        model.removeDraftMention(at: 1)
        XCTAssertEqual(model.draftMentions.count, 1)

        // 5. Submit expands remaining chip via `client_core` and clears chips.
        model.submit()
        try await waitUntil { !model.busy }
        let drafts = harness.core.events.all.compactMap { if case .draft_set(let value) = $0 { return value }; return nil }
        let sends = harness.core.events.all.compactMap { if case .send(let value) = $0 { return value }; return nil }
        let sentText = try XCTUnwrap(drafts.last?.text)
        XCTAssertTrue(sentText.contains("@[Moss](companion:cmp_1?workspace_id=verde-companions&local_thread_id=ct_1&host=rt_mac)"))
        XCTAssertTrue(sentText.contains("@src/main.zig"))
        XCTAssertFalse(sentText.contains("chat:ws_2/th_2"))
        XCTAssertEqual(sends.count, 1)
        XCTAssertEqual(sends.first?.draft_revision, drafts.last?.intent_id)
        XCTAssertTrue(model.draftMentions.isEmpty)

        chat.stop(); await harness.close()
    }

    @MainActor
    func testComposerModelPreservesDraftMentionsWhenFlushFails() async throws {
        let harness = ChatHarness()
        try await harness.launch { $0.rejectDraft = true }
        let chat = TranscriptModel(browse: harness.browse, workspaceID: chatWS, threadID: chatThread)
        chat.start(); chat.setVisible(true)
        try await waitUntil { chat.composer != nil }
        let model = chat.input
        model.adopt(chat.composer)

        let companionItem = MentionRankedItem(
            kind: .companion,
            title: "Moss",
            subtitle: "Linux",
            score: 800,
            companion_id: "cmp_1",
            workspace_id: companionsWorkspaceID,
            thread_id: "ct_1",
            placeholder: "@Moss",
            token: "@[Moss](companion:cmp_1?workspace_id=verde-companions&local_thread_id=ct_1)"
        )
        model.edit("Ping @mo", selection: NSRange(location: 8, length: 0))
        model.acceptMentionItem(companionItem)
        XCTAssertEqual(model.text, "Ping @Moss ")
        XCTAssertEqual(model.draftMentions.count, 1)

        model.submit()
        try await waitUntil { !model.busy }
        XCTAssertEqual(model.text, "Ping @Moss ")
        XCTAssertEqual(model.draftMentions.count, 1)
        XCTAssertEqual(harness.core.events.count { if case .send = $0 { return true }; return false }, 0)

        chat.stop(); await harness.close()
    }
}

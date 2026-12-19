package dev.verdeai.core

import dev.verdeai.app.JniMentionEngine
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.decodeFromString
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import org.junit.Assert.*
import org.junit.Test

/**
 * Plain-JUnit JNI tests against the real native `client_core` (`zig build jvm-lib`) for stateless
 * `mention_search`, `mention_expand`, `mention_parse`, and `markdown` mention AST nodes.
 * Plain JUnit on purpose: Robolectric sandboxes would load the native library in a second class loader.
 */
class MentionsJniTest {
    @Test fun mentionSearchRanksCompanionsChatsFilesAndEmitsCrossHostToken() = runBlocking {
        val request = MentionSearchRequest(
            query = "",
            active_host_id = "host-a",
            active_host_runtime_id = "rt-alpha",
            active_workspace_id = "ws-1",
            active_thread_id = "th-current",
            show_host_labels = true,
            limit = 16,
            companions = listOf(
                MentionCompanionCandidate(
                    id = "cmp-local",
                    title = "Moss",
                    workspace_id = "verde-companions",
                    thread_id = "th-moss",
                    host_id = "host-a",
                    host_runtime_id = "rt-alpha",
                    host_label = "Studio",
                    last_active_ms = 5_000L,
                ),
                MentionCompanionCandidate(
                    id = "cmp-remote",
                    title = "Juniper",
                    workspace_id = "verde-companions",
                    thread_id = "th-juniper",
                    host_id = "host-b",
                    host_runtime_id = "rt-beta",
                    host_label = "SLS",
                    last_active_ms = 9_000L,
                ),
            ),
            chats = listOf(
                MentionChatCandidate(
                    workspace_id = "ws-1",
                    workspace_label = "verde",
                    thread_id = "th-current",
                    title = "Current chat should be excluded",
                    host_id = "host-a",
                    host_runtime_id = "rt-alpha",
                    host_label = "Studio",
                    last_active_ms = 20_000L,
                ),
                MentionChatCandidate(
                    workspace_id = "ws-2",
                    workspace_label = "mirage",
                    thread_id = "th-pins",
                    title = "Fix pins",
                    host_id = "host-b",
                    host_runtime_id = "rt-beta",
                    host_label = "SLS",
                    last_active_ms = 8_000L,
                ),
            ),
            files = listOf(
                MentionFileCandidate(
                    path = "src/main.zig",
                    relative_path = "src/main.zig",
                    file_name = "main.zig",
                ),
            ),
        )

        val ranked = JniMentionEngine.search(request)
        // Companions first (most recently active first), then chats (excluding active thread), then files.
        assertEquals(
            listOf(MentionKind.companion, MentionKind.companion, MentionKind.chat, MentionKind.file),
            ranked.map { it.kind },
        )
        assertEquals(listOf("Juniper", "Moss", "Fix pins", "main.zig"), ranked.map { it.title })

        val remoteCompanion = ranked[0]
        assertEquals("SLS", remoteCompanion.subtitle)
        assertEquals("rt-beta", remoteCompanion.host)
        assertEquals("@Juniper", remoteCompanion.placeholder)
        assertTrue(remoteCompanion.token.contains("host=rt-beta"))

        val localCompanion = ranked[1]
        assertNull(localCompanion.host)
        assertFalse(localCompanion.token.contains("host="))

        val remoteChat = ranked[2]
        assertEquals("mirage \u00b7 SLS", remoteChat.subtitle)
        assertEquals("rt-beta", remoteChat.host)
        assertEquals("@Fix pins", remoteChat.placeholder)
        assertEquals("@[Fix pins](chat:ws-2/th-pins?host=rt-beta)", remoteChat.token)

        // Fuzzy matching finds across title and host/workspace subtitle.
        val fuzzy = JniMentionEngine.search(request.copy(query = "fpn"))
        assertEquals(listOf("Fix pins"), fuzzy.map { it.title })
    }

    @Test fun mentionExpandAndParseRoundTripLocalAndCrossHostTokens() = runBlocking {
        val localRef = MentionRef(
            kind = MentionRefKind.companion,
            title = "Moss",
            companion_id = "cmp-local",
            workspace_id = "verde-companions",
            thread_id = "th-moss",
            host = null,
        )
        val remoteChatRef = MentionRef(
            kind = MentionRefKind.chat,
            title = "Fix pins",
            companion_id = null,
            workspace_id = "ws-2",
            thread_id = "th-pins",
            host = "rt-beta",
        )
        val expanded = JniMentionEngine.expand(
            MentionExpandRequest(
                draft = "Ask @Moss to check @Fix pins please.",
                chips = listOf(
                    MentionDraftChip("@Moss", localRef),
                    MentionDraftChip("@Fix pins", remoteChatRef),
                ),
            ),
        )
        assertEquals(
            "Ask @[Moss](companion:cmp-local?workspace_id=verde-companions&local_thread_id=th-moss) " +
                "to check @[Fix pins](chat:ws-2/th-pins?host=rt-beta) please.",
            expanded,
        )

        val parsed = JniMentionEngine.parse(MentionParseRequest(expanded))
        assertEquals(2, parsed.size)
        assertEquals(localRef, parsed[0].ref)
        assertEquals(remoteChatRef, parsed[1].ref)

        // Markdown AST also emits MarkdownNode.mention for both tokens.
        val mdReq = buildJsonObject {
            put("utility", "markdown")
            put("text", expanded)
        }.toString()
        val mdBytes = JniCoreBridge.renderQuery(mdReq)
        val mdQuery = CoreJson.decodeFromString<MarkdownQuery>(mdBytes.decodeToString())
        assertNull(mdQuery.error)
        val mentions = mutableListOf<Pair<String?, MentionRef>>()
        fun collect(nodes: List<MarkdownNode>) {
            for (n in nodes) {
                n.mention?.let { mentions += n.text to it }
                collect(n.children)
            }
        }
        collect(mdQuery.data?.nodes.orEmpty())
        assertEquals(listOf("@Moss" to localRef, "@Fix pins" to remoteChatRef), mentions)
    }
}

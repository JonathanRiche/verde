package dev.verdeai.app

import dev.verdeai.core.*
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.serialization.json.*
import org.junit.Assert.*
import org.junit.Test

/** Create pull request: field adoption and the core adapter. Fixture views only; nothing reaches a daemon. */
class PullRequestTest {
    private fun view(state: String = "ready", suggestion: String, revision: Long, explicit: Boolean = false) =
        GitPrView(state = state, workspace_id = "ws", thread_id = "chat", suggestion = suggestion, suggestion_revision = revision, suggestion_explicit = explicit)

    @Test fun modelTextReplacesTheFieldUnlessTheUserEditedIt() {
        var draft = adoptPrSuggestion(GitPrDraft(), view(suggestion = "Feature x\n\n- a", revision = 1))
        assertEquals("Feature x\n\n- a", draft.text)
        draft = adoptPrSuggestion(draft, view(suggestion = "Add dark mode", revision = 2))
        assertEquals("Add dark mode", draft.text)
        // Edited: the next suggestion does not overwrite it, and is not re-applied later.
        draft = draft.copy(text = "My title")
        draft = adoptPrSuggestion(draft, view(suggestion = "Other", revision = 3))
        assertEquals("My title", draft.text)
        assertEquals(3L, draft.revision)
        assertSame(draft, adoptPrSuggestion(draft, view(suggestion = "Other", revision = 3)))
        // An explicit regenerate replaces edits.
        assertEquals("Fresh", adoptPrSuggestion(draft, view(suggestion = "Fresh", revision = 4, explicit = true)).text)
        // Not while preparing or after the result.
        assertSame(draft, adoptPrSuggestion(draft, view(state = "created", suggestion = "x", revision = 9)))
    }

    @Test fun summaryShowsTheThreeNewestSubjects() {
        assertEquals(listOf("• a", "• b"), prSubjectLines(listOf("a", "b")))
        assertEquals(listOf("… 2 earlier · c", "• d", "• e"), prSubjectLines(listOf("a", "b", "c", "d", "e")))
    }

    private class Connection : GitCoreConnection {
        override val views = MutableStateFlow<Map<String, JsonElement>>(emptyMap())
        override val operations = MutableStateFlow<OperationsQuery?>(null)
        val sent = mutableListOf<Event>()
        override suspend fun query(selector: String) = views.value[selector] ?: error("missing_fixture")
        override suspend fun send(event: (Long, Long) -> Event) { sent += event(100, 200) }
    }

    @Test fun adapterSendsPrIntentsAndProjectsViewsAndOffers() = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
        val core = Connection()
        val adapter = CoreGitChangesClient(core, scope)
        try {
            val chat = GitChat("ws", "chat")
            core.views.value = mapOf(
                "git_pull_request" to CoreJson.parseToJsonElement("""{"api_version":1,"revision":"1","error":null,"data":{
                    "state":"ready","workspace_id":"ws","thread_id":"chat","can_create":true,"suggestion":"Feature x","suggestion_revision":1,
                    "prepared":{"root":"/repo","name":"repo","branch":"feature/x","base":"main","repository":"o/r","commits":2,"subjects":["a","b"],"title":"Feature x"}}}"""),
                "git_status" to CoreJson.parseToJsonElement("""{"api_version":1,"revision":"1","error":null,"data":{
                    "status":{"workspace_id":"ws","local_thread_id":"chat","repos":[{"root":"/repo","name":"repo","branch":"feature/x","upstream":"origin/feature/x","has_remote":true,"github":true,"ahead_of_default":2}]},
                    "pull_request_root":"/repo","pull_request_url":"https://github.com/o/r/pull/3"}}"""),
            )
            adapter.prPrepare(chat, "/repo")
            adapter.prCreate("Title\n\nBody", draft = true)
            adapter.prMessage()
            adapter.prClose()
            val prepare = core.sent[0] as EventGitPrPrepare
            assertEquals("/repo", prepare.root)
            assertEquals("chat", prepare.thread_id)
            val create = core.sent[1] as EventGitPrCreate
            assertEquals("Title\n\nBody", create.text)
            assertTrue(create.draft)
            assertTrue(core.sent[2] is EventGitPrMessage)
            assertTrue(core.sent[3] is EventGitPrClose)
            withTimeout(5000) { while (adapter.snapshot.value.pullRequest == null) yield() }
            val snapshot = adapter.snapshot.value
            assertEquals("feature/x", snapshot.pullRequest!!.prepared!!.branch)
            assertEquals(GitPrOffer("/repo", "https://github.com/o/r/pull/3"), snapshot.prOffers[chat])
            assertTrue(snapshot.branches[chat]!!.single().github)
            assertEquals(2, snapshot.branches[chat]!!.single().aheadOfDefault)
        } finally { adapter.close(); scope.cancel() }
    }
}

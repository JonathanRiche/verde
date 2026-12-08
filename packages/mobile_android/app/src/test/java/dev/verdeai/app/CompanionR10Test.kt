package dev.verdeai.app

import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.getOrNull
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.unit.dp
import dev.verdeai.core.*
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.serialization.json.JsonElement
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** R10: self-change chips open the exact change the daemon recorded when the tool ran. */
@OptIn(ExperimentalTestApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w411dp-h900dp")
class CompanionR10Test {
    @get:Rule val compose = createComposeRule()

    private fun tool(id: String, title: String, input: String, output: String? = null) =
        ChatRow(id, "assistant", kind = "tool", body = "", created_at_ms = 50, tool = ChatTool("call-$id", "mcp", "completed", title = title, input = input, output = output))

    private val append = CompanionChange(id = "chg_00000000000000a1", tool = "update_soul", target = "soul", op = "append", created_at_ms = 40,
        summary = "Added 2 lines to SOUL.md", file = "SOUL.md", hunks = listOf(CompanionChangeHunk("context", "Curious."),
            CompanionChangeHunk("add", ""), CompanionChangeHunk("add", "Loves tidy diffs.")))
    private val replace = CompanionChange(id = "chg_00000000000000b2", tool = "update_user", target = "user", op = "replace",
        hunks = listOf(CompanionChangeHunk("context", "Name: Sam"), CompanionChangeHunk("remove", "Shell: bash"), CompanionChangeHunk("add", "Shell: fish"),
            CompanionChangeHunk("context", "…", gap = true)))
    private fun ref(changeId: String? = "chg_00000000000000a1", requested: String? = null) =
        ChangeRef("a", changeId, "call-t1", COMPANIONS_WORKSPACE_ID, "ta", "✏️ Updated personality", 40, requested)

    @Test fun chipsFindTheirChangeIdOrToolCall() {
        val row = tool("t1", "verde.update_soul", """{"append":"Loves tidy diffs."}""",
            """{"content":[{"type":"text","text":"{\"companion_id\":\"a\",\"memory_id\":\"x\",\"file\":\"soul\",\"change_id\":\"chg_00000000000000a1\"}"}]}""")
        val r = changeRefFor(row, "a", COMPANIONS_WORKSPACE_ID, "ta", "Updated personality")
        assertEquals("chg_00000000000000a1", r.changeId)
        assertEquals("chg_00000000000000a1", r.key)
        assertEquals("call-t1", r.toolCallId)
        assertEquals("Loves tidy diffs.", r.requested)
        // Legacy: no change_id in the result, looked up by its tool call.
        val legacy = changeRefFor(tool("t2", "verde.update_soul", """{"body":"# Juniper"}""", """{"file":"soul"}"""), "a", COMPANIONS_WORKSPACE_ID, "ta", "x")
        assertNull(legacy.changeId)
        assertEquals("tool:call-t2", legacy.key)
        assertEquals("# Juniper", legacy.requested)
        assertTrue(isRuleChangeRow(tool("t3", "verde.add_rule", "{}")))
        assertFalse(isRuleChangeRow(tool("t4", "verde.commit", "{}")))
    }

    @Test fun linesShowAddsRemovesAndFieldPairs() {
        assertEquals(listOf(" ", "+", "+"), changeLines(append).map { it.sign })
        assertEquals(listOf("context", "remove", "add", "gap"), changeLines(replace).map { it.kind })
        val fields = CompanionChange(id = "c", fields = listOf(CompanionChangeField("autonomy", "steady", "careful"), CompanionChangeField("text", after = "be brief")))
        assertEquals(listOf("− autonomy: steady", "+ autonomy: careful", "+ text: be brief"), changeLines(fields).map { "${it.sign} ${it.text}" })
        assertEquals("  Curious.\n+ \n+ Loves tidy diffs.", changeCopyText(append))
        assertEquals(LEGACY_CHANGE_TEXT, changeStateText(CompanionChangeView(state = "legacy")))
        assertTrue(changeStateText(CompanionChangeView(state = "unavailable", reason = "redacted"))!!.contains("forgotten"))
        assertNull(changeStateText(CompanionChangeView(state = "ready", change = append)))
    }

    @Test fun appendRendersOnlyAddedLines() {
        compose.setContent { VerdeTheme { ChangeDetailBody(ref(), CompanionChangeView("chg_00000000000000a1", "ready", change = append), {}, {}) } }
        compose.onAllNodesWithTag("change-line-add", useUnmergedTree = true).assertCountEquals(2)
        compose.onAllNodesWithTag("change-line-remove", useUnmergedTree = true).assertCountEquals(0)
        compose.onNodeWithContentDescription("Added: Loves tidy diffs.").assertExists()
        compose.onNodeWithText("Added 2 lines to SOUL.md", substring = true).assertExists()
    }

    @Test fun replaceRendersRemoveAddPairs() {
        compose.setContent { VerdeTheme { ChangeDetailBody(ref("chg_00000000000000b2"), CompanionChangeView("chg_00000000000000b2", "ready", change = replace), {}, {}) } }
        compose.onAllNodesWithTag("change-line-remove", useUnmergedTree = true).assertCountEquals(1)
        compose.onAllNodesWithTag("change-line-add", useUnmergedTree = true).assertCountEquals(1)
        compose.onNodeWithContentDescription("Removed: Shell: bash").assertExists()
        compose.onNodeWithContentDescription("Unchanged lines skipped").assertExists()
    }

    @Test fun legacyShowsTheHonestTextAndTheRequestedChange() {
        compose.setContent { VerdeTheme { ChangeDetailBody(ref(null, requested = "Loves tidy diffs."), CompanionChangeView("tool:call-t1", "legacy"), {}, {}) } }
        compose.onNodeWithText(LEGACY_CHANGE_TEXT).assertExists()
        compose.onNodeWithText("Requested change").assertExists()
        compose.onNodeWithTag("change-requested", useUnmergedTree = true).assertExists()
        compose.onAllNodesWithTag("change-line-add", useUnmergedTree = true).assertCountEquals(0)
    }

    @Test fun redactedShowsNoText() {
        compose.setContent { VerdeTheme { ChangeDetailBody(ref(), CompanionChangeView("chg_00000000000000a1", "unavailable", reason = "redacted",
            change = append.copy(hunks = emptyList(), unavailable = "redacted")), {}, {}) } }
        compose.onNodeWithText("forgotten", substring = true).assertExists()
        compose.onAllNodesWithTag("change-lines", useUnmergedTree = true).assertCountEquals(0)
        compose.onNodeWithText("Requested change").assertDoesNotExist()
    }

    @Test fun escapeAndCloseDismiss() {
        var closed = 0
        compose.setContent { VerdeTheme { ChangeDetailBody(ref(), CompanionChangeView(state = "loading"), { closed++ }, {}) } }
        compose.onNodeWithText("Loading…").assertExists()
        compose.onNodeWithTag("change-close").performClick()
        compose.onNodeWithTag("change-close").requestFocus()
        compose.onNodeWithTag("change-close").performKeyInput { pressKey(androidx.compose.ui.input.key.Key.Escape) }
        assertEquals(2, closed)
    }

    @Test fun tappingAChipOpensTheSheetAndKeepsTheTranscriptScroll() {
        lateinit var state: androidx.compose.foundation.lazy.LazyListState
        val chip = SelfChip("t1", "✏️ Updated personality", true, 40)
        var open by mutableStateOf(false)
        compose.setContent {
            VerdeTheme {
                state = rememberLazyListState()
                LazyColumn(Modifier.fillMaxSize().testTag("list"), state = state) {
                    items(80) { i ->
                        if (i == 30) SelfToolChip(chip, onOpen = {}, onShow = { open = true })
                        else Text("row $i", Modifier.height(40.dp))
                    }
                }
                if (open) ChangeDetailSheet(ref(), CompanionChangeView("chg_00000000000000a1", "ready", change = append), onDismiss = { open = false }, onRetry = {})
            }
        }
        compose.onNodeWithTag("list").performScrollToIndex(28)
        compose.waitForIdle()
        val before = state.firstVisibleItemIndex to state.firstVisibleItemScrollOffset
        compose.onNodeWithContentDescription("✏️ Updated personality").assertHasClickAction().performClick()
        compose.waitForIdle()
        compose.onNodeWithTag("change-detail").assertExists()
        assertEquals(before, state.firstVisibleItemIndex to state.firstVisibleItemScrollOffset)
        // Dismissing (Close and Escape are covered by escapeAndCloseDismiss) leaves the scroll as it was.
        compose.runOnIdle { open = false }
        compose.waitForIdle()
        assertEquals(before, state.firstVisibleItemIndex to state.firstVisibleItemScrollOffset)
    }

    @Test fun chipIsAKeyboardButtonNamedShowWhatChanged() {
        var shown = 0
        compose.setContent { VerdeTheme { RuleNoticeChip(RuleChip("t1", "📌 Rule saved — be brief", 1), onOpen = {}, onShow = { shown++ }) } }
        val node = compose.onNodeWithContentDescription("📌 Rule saved — be brief")
        node.assert(SemanticsMatcher("click label") { it.config.getOrNull(androidx.compose.ui.semantics.SemanticsActions.OnClick)?.label == "Show what changed" })
        node.requestFocus()
        node.performKeyInput { pressKey(androidx.compose.ui.input.key.Key.Enter) }
        node.performKeyInput { pressKey(androidx.compose.ui.input.key.Key.Spacebar) }
        assertEquals(2, shown)
    }

    @Test fun sessionLoadsChangesAndReadsTheirViews() = runBlocking {
        val core = object : CompanionCore {
            override val views = MutableStateFlow<Map<String, JsonElement>>(emptyMap())
            override val operations = MutableStateFlow<OperationsQuery?>(null)
            val sent = mutableListOf<Event>()
            override suspend fun query(selector: String) = views.value[selector] ?: error("missing")
            override suspend fun send(event: (Long, Long) -> Event) { sent += event(1, 2) }
        }
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
        try {
            val session = CompanionSession(core, scope)
            session.loadChange(ref(null))
            val load = core.sent.filterIsInstance<EventCompanionChangeLoad>().single()
            assertEquals("a", load.companion_id); assertNull(load.change_id); assertEquals("call-t1", load.tool_call_id)
            assertEquals(COMPANIONS_WORKSPACE_ID, load.workspace_id); assertEquals("ta", load.thread_id)
            core.views.value = mapOf("companion_change:chg_00000000000000a1" to CoreJson.encodeToJsonElement(CompanionChangeQuery.serializer(),
                CompanionChangeQuery(1, "1", CompanionChangeView("chg_00000000000000a1", "ready", change = append), null)))
            assertEquals("Loves tidy diffs.", session.changes.value?.get("chg_00000000000000a1")?.change?.hunks?.last()?.text)
        } finally { scope.cancel() }
    }
}

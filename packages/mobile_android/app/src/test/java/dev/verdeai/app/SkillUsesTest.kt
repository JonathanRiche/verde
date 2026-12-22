package dev.verdeai.app

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.width
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.semantics.getOrNull
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.unit.dp
import dev.verdeai.core.*
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** "Using skill" chips: where they sit, what they open, and how they read. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class SkillUsesTest {
    @get:Rule val compose = createComposeRule()

    private val council = ChatSkillUse("game-council", "/h/skills/game-council/SKILL.md", open = "file")
    private val deploy = ChatSkillUse("deploy", "/p/companions/cmp_a/skills/deploy/SKILL.md", companion_id = "cmp_a", open = "companion")

    private fun tool(id: String, vararg uses: ChatSkillUse, body: String = "", call: String = "call-$id") = ChatRow(id = id, role = "system", kind = "tool",
        body = body, created_at_ms = 1, tool = ChatTool(id = call, kind = "read", title = "Read", status = "completed"), skill_uses = uses.toList())

    private fun view(rows: List<ChatRow>, running: Boolean = false) = ChatThreadView(
        thread = ThreadSummary(workspace_id = "ws", thread_id = "t", title = "T", provider = "", model = "", cwd = "", open = true, archived = false,
            status = "idle", last_activity_at_ms = 0L, history_bucket = ""),
        rows = rows, page = ChatPage(has_older = false, cursor = null, loading = false),
        turn = if (running) ChatTurn(turn_id = "turn", status = "running", elapsed_ms = 0, after_seq = "0", stop_pending = false) else null,
        approval = null, usage = null, stale = false, error = null)

    private fun shown(rows: List<ChatRow>, running: Boolean = false) = withSkillUses(transcriptItems(view(rows, running)), "h", "ws", "t")
    private fun user(id: String) = ChatRow(id = id, role = "user", kind = "message", body = "hi")
    private fun reply(id: String) = ChatRow(id = id, role = "assistant", kind = "message", body = "done")

    @Test fun oneChipPerUseAfterTheCollapsedGroupThatOpenedIt() {
        val rows = listOf(user("u"), tool("a"), tool("b", council, deploy), reply("r"))
        assertEquals(listOf("r:u", "g:tool:a", "skill:b:0", "skill:b:1", "r:r"), shown(rows).map { it.key })
        // The row itself is untouched, and a repeated entry is not folded away here.
        assertEquals(rows.subList(1, 3), (shown(rows)[1] as TranscriptItem.ToolGroup).rows)
        assertEquals(listOf("r:x", "skill:x:0", "skill:x:1"), shown(listOf(tool("x", council, council))).map { it.key })
        // Text that only mentions a skill makes no chip.
        val plain = listOf(tool("y", body = "cat /h/skills/x/SKILL.md"))
        assertEquals(transcriptItems(view(plain)), shown(plain))
    }

    @Test fun chipsStayWhileACompanionTurnFoldsItsToolRows() {
        val rows = listOf(user("u"), tool("a", council), tool("b"))
        val live = liveTurnSplit(shown(rows, running = true))
        assertEquals(listOf("r:u", "skill:a:0", "working"), live.items.map { it.key })
        assertEquals(1, live.hidden.size)
        // The turn ends: the same chip, by the same key.
        assertTrue(shown(rows).any { it.key == "skill:a:0" })
    }

    @Test fun targetsFollowOpenAndNeverGuess() {
        fun target(use: ChatSkillUse, row: ChatRow = tool("a")) = skillUseTarget(use, row, "h", "ws", "t")
        assertEquals(SkillUseTarget("h", "ws", "t", "call-a", "game-council", council.path), target(council))
        assertEquals("cmp_a", target(deploy)?.companionId)
        assertNull(target(council.copy(open = "none")))
        assertNull(target(council.copy(open = "elsewhere")))
        assertNull(target(deploy.copy(companion_id = "")))
        assertNull(target(council, tool("a", call = "")))
        assertTrue(skillUseChips(transcriptItems(view(listOf(tool("a", council.copy(name = " "))))), "h", "ws", "t").isEmpty())
    }

    @Test fun relativeLinksBelongToTheSkillFolder() {
        fun path(raw: String, skill: String = council.path) = skillCitation(FileCitation(path = raw), skill).path
        assertEquals("/h/skills/game-council/references/a.md", path("./references/a.md"))
        assertEquals("/etc/x", path("/etc/x"))
        assertEquals("a.md", path("a.md", skill = ""))
    }

    @Test fun failuresUseTheSkillWording() {
        assertEquals("This skill is no longer there.", skillReadErrorText("not_found"))
        assertEquals("You don't have access to this skill.", skillReadErrorText("forbidden"))
        assertEquals("This skill can't be read.", skillReadErrorText("skill_unreadable"))
        for (same in listOf("skill_too_large", "offline", "timeout", "insufficient_scope", "odd")) assertEquals(skillErrorText(same), skillReadErrorText(same))
        assertEquals("Skills need a newer Verde.", skillReadErrorText("method_not_found"))
    }

    @OptIn(androidx.compose.ui.test.ExperimentalTestApi::class)
    @Test fun aChipIsANamedKeyboardButton() {
        var opened = 0
        compose.setContent { VerdeTheme { SkillUseChip("game-council") { opened++ } } }
        val chip = compose.onNodeWithContentDescription("Open skill game-council")
        chip.assertHasClickAction()
        assertEquals(Role.Button, chip.fetchSemanticsNode().config.getOrNull(SemanticsProperties.Role))
        assertEquals("Open skill", chip.fetchSemanticsNode().config.getOrNull(SemanticsActions.OnClick)?.label)
        chip.performClick()
        chip.requestFocus()
        chip.assertIsFocused()
        chip.performKeyInput { pressKey(Key.Enter); pressKey(Key.Spacebar) }
        assertEquals(3, opened)
    }

    @Test fun anUnopenableUseIsAPlainLabel() {
        compose.setContent { VerdeTheme { SkillUseChip("private-notes", null) } }
        compose.onNodeWithContentDescription("Using skill: private-notes").assertHasNoClickAction()
        compose.onNodeWithContentDescription("Open skill", substring = true).assertDoesNotExist()
    }

    @Test fun aLongNameIsCutOnScreenAndWholeForTalkBack() {
        val name = "a-very-long-skill-name-".repeat(8)
        compose.setContent { VerdeTheme { Box(Modifier.width(240.dp)) { SkillUseChip(name) {} } } }
        val bounds = compose.onNodeWithContentDescription("Open skill $name").getUnclippedBoundsInRoot()
        assertTrue(bounds.right - bounds.left <= 240.dp)
        assertTrue(bounds.bottom - bounds.top < 48.dp)
    }

    @Test fun theTranscriptChipHandsItsTargetToTheApp() {
        val opened = mutableListOf<SkillUseTarget>()
        val chip = shown(listOf(tool("a", council))).last() as TranscriptItem.Extra
        compose.setContent { VerdeTheme { CompositionLocalProvider(LocalOpenSkillUse provides { opened += it }) { chip.content() } } }
        compose.onNodeWithTag(SKILL_USE_CHIP).performClick()
        assertEquals(listOf(SkillUseTarget("h", "ws", "t", "call-a", "game-council", council.path)), opened)
    }
}

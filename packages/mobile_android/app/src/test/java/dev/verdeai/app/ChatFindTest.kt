package dev.verdeai.app

import androidx.compose.foundation.layout.Column
import androidx.compose.material3.Button
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.text.AnnotatedString
import dev.verdeai.core.ChatRow
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@OptIn(ExperimentalTestApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w411dp-h900dp")
class ChatFindTest {
    @get:Rule val compose = createComposeRule()

    @Test fun hardwareShortcutsOpenStepAndCloseFind() {
        val directions = mutableListOf<String>()
        val find = LocalChatFind()
        val rows = listOf(ChatRow(id = "m", role = "user", body = "sample sample"))
        compose.setContent {
            VerdeTheme {
                Column(Modifier.chatFindKeys(find.active, {
                    find.open()
                    find.update("sample", false, false)
                }, find::close)) {
                    Button({}) { Text("Transcript") }
                    find.view(rows)?.let { ChatFindBar(it, 0, find::update, { direction -> directions.add(direction) }, find::close) }
                }
            }
        }
        compose.onNodeWithText("Transcript").performSemanticsAction(androidx.compose.ui.semantics.SemanticsActions.RequestFocus)
        compose.onRoot().performKeyInput { keyDown(Key.CtrlLeft); pressKey(Key.F); keyUp(Key.CtrlLeft) }
        compose.onNodeWithContentDescription("Search in chat").assertExists()
        compose.onRoot().performKeyInput {
            pressKey(Key.Enter)
            keyDown(Key.ShiftLeft)
            pressKey(Key.Enter)
            keyUp(Key.ShiftLeft)
            pressKey(Key.Escape)
        }
        compose.onNodeWithContentDescription("Search in chat").assertDoesNotExist()
        assertEquals(listOf("older", "newer"), directions)
    }

    @Test fun coveringTheAppClearsFindBeforeUnlock() {
        var covered by mutableStateOf(false)
        val find = LocalChatFind().apply { open(); update("sample", true, true) }
        compose.setContent {
            VerdeTheme {
                CompositionLocalProvider(LocalAppLocked provides covered) {
                    ClearChatFindOnLock(find.active, find::close)
                }
            }
        }
        compose.runOnIdle { covered = true }
        compose.waitForIdle()
        compose.runOnIdle {
            assertFalse(find.active)
            covered = false
            find.open()
            val reopened = find.view(emptyList())!!
            assertEquals("", reopened.query)
            assertFalse(reopened.include_tools)
            assertFalse(reopened.case_sensitive)
        }
    }

    @Test fun detachedStripOffersReturnToLiveTail() {
        var jumped = false
        compose.setContent { VerdeTheme { TranscriptLatestStrip(detached = true) { jumped = true } } }
        compose.onNodeWithContentDescription("Viewing earlier messages · Jump to latest").performClick()
        compose.runOnIdle { assertTrue(jumped) }
    }

    @Test fun highlightingUsesUtf16RangesAndCapsSpansPerMessage() {
        val styled = FindHighlighter(FindHighlight("x", false, 2)).apply(AnnotatedString("🙂" + "X".repeat(70)))
        assertEquals(64, styled.spanStyles.size)
        assertEquals(2, styled.spanStyles.first().start)
        assertNotEquals(styled.spanStyles[0].item.background, styled.spanStyles[1].item.background)
        val late = FindHighlighter(FindHighlight("x", false, 70)).apply(AnnotatedString("X".repeat(70)))
        assertEquals(64, late.spanStyles.size)
        assertEquals(69, late.spanStyles.last().start)
        assertEquals(emptyList<IntRange>(), findRanges("Ä", "ä", false, 5))
    }

    @Test fun metaFAndF3ShortcutsAndByteFramedDiffsWorkCleanly() {
        assertEquals(FindKey.Open, findKey(Key.F, ctrl = false, shift = false, active = false, field = false, meta = true))
        assertEquals(FindKey.Older, findKey(Key.F3, ctrl = false, shift = false, active = true, field = false))
        assertEquals(FindKey.Newer, findKey(Key.F3, ctrl = false, shift = true, active = true, field = false))
        val find = LocalChatFind().apply { open(); update("0", true, true) }
        val diffRow = ChatRow(id = "d", role = "system", body = "VERDE_DIFF_V2\nFILE\t13\t0\t0\t0\nexample.swift")
        assertEquals(0L, find.view(listOf(diffRow))?.total_occurrences)
        find.update("example.swift", true, true)
        assertEquals(1L, find.view(listOf(diffRow))?.total_occurrences)
        val trailingRow = ChatRow(id = "q", role = "assistant", body = "Done!\r\n\r\n<no_reply/>")
        find.update("no_reply", false, false)
        assertEquals(0L, find.view(listOf(trailingRow))?.total_occurrences)
        find.update("Done", false, false)
        assertEquals(1L, find.view(listOf(trailingRow))?.total_occurrences)
        val bareProseRow = ChatRow(id = "p", role = "assistant", body = "Return token:\nno_reply")
        find.update("no_reply", false, false)
        assertEquals(1L, find.view(listOf(bareProseRow))?.total_occurrences)
    }
}

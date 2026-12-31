package dev.verdeai.app

import androidx.compose.foundation.layout.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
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
import org.robolectric.annotation.GraphicsMode

private const val OLD_TEXT = "The user asked you to decide. Pick the option you recommend and carry on."

private fun event(state: String, topic: String? = "Shovel size", id: String = "dec") = ChatSystemEvent("delegation", id, "moss", "Moss", topic, state)
private fun row(id: String, event: ChatSystemEvent?, role: String = "system", body: String = "Delegated to Moss: Shovel size", message: String? = null) =
    ChatRow(id, role, author = if (role == "system") "System" else "You", body = body, message_id = message, system_event = event)

private fun view(vararg rows: ChatRow) = ChatThreadView(ThreadSummary("ws", "moss-chat", "Moss", "codex", null, "", true, false, null, "idle", "Today"),
    rows.toList(), ChatPage(false, null, false), null, null, null, false, null)

private fun card(status: String = "resolved", by: String? = "companion") =
    ChatQuestionCard("dec", "ws", "moss-chat", "u", "Shovel size", status, emptyList(), companion_name = "Moss", decided_by = by)

class DelegationLogicTest {
    @Test fun everyStateHasItsOwnLine() {
        assertEquals("Delegated to Moss · Shovel size", delegationLabel(event("delegated")))
        assertEquals("Delegated to Moss", delegationLabel(event("delegated", topic = " ")))
        assertEquals("Moss decided · Shovel size", delegationLabel(event("decided")))
        assertEquals("Moss needs your answer · Shovel size", delegationLabel(event("returned")))
        assertEquals("Delegation closed · Shovel size", delegationLabel(event("closed", topic = "Shovel\nsize")))
        assertEquals("Delegated to your companion", delegationLabel(ChatSystemEvent("delegation", state = "delegated")))
    }

    @Test fun theHostsMarkWinsOverEveryTextRule() {
        // A steer, a delegate wake and an instruction all read as ordinary or hidden rows without the mark.
        val steer = row("s", event("delegated", id = "a"), role = "user", body = OLD_TEXT, message = "turn:x:steer:decision-delegated:a")
        val wake = row("w", event("decided", id = "b"), body = "[Verde] The user asked you to decide.", message = "turn:child-event:question:delegate:b:user")
        val items = transcriptItems(view(steer, wake))
        assertEquals(listOf("a", "b"), items.map { (it as TranscriptItem.Delegation).event.decision_id })
    }

    @Test fun aPersonTypingTheOldInstructionStaysAMessage() {
        val typed = row("u", null, role = "user", body = OLD_TEXT, message = "m1:user")
        assertEquals(typed, (transcriptItems(view(typed)).single() as TranscriptItem.Message).row)
        // Any other mark isn't a delegation either.
        val other = row("o", ChatSystemEvent("something_new"), role = "user", body = "Hello")
        assertTrue(transcriptItems(view(other)).single() is TranscriptItem.Message)
    }

    @Test fun crewReviewsStayHidden() {
        val review = row("r", null, role = "user", body = "[Verde] A crew question is ready for your review.", message = "turn:child-event:question:review:dec:user")
        assertTrue(transcriptItems(view(review)).isEmpty())
    }

    @Test fun oneRowPerDecisionThatASettledCardReplaces() {
        val first = row("one", event("delegated"))
        val again = row("two", event("delegated"))
        val reply = row("reply", null, role = "assistant", body = "On it")
        // Reading the same rows again gives the same items, so nothing jumps.
        val items = transcriptItems(view(first, reply, again))
        assertEquals(listOf("r:reply", "r:two"), items.map { it.key })
        assertEquals(items, transcriptItems(view(first, reply, again)))
        fun states(cards: List<ChatQuestionCard>, anchored: Set<String> = emptySet()) =
            settleDelegations(items, cards, anchored).filterIsInstance<TranscriptItem.Delegation>().map { it.event.state }
        assertEquals(emptyList<String>(), states(listOf(card()), setOf("dec")))
        // The card isn't in view: the row stays, with what became of the decision.
        assertEquals(listOf("decided"), states(listOf(card())))
        assertEquals(listOf("closed"), states(listOf(card(by = "user"))))
        assertEquals(listOf("returned"), states(listOf(card("open", null))))
        assertEquals(listOf("delegated"), states(emptyList()))
    }

    @Test fun aCardCanBeAnchoredAtTheRowItReplaces() {
        val items = transcriptItems(view(row("d", event("delegated"), role = "user", message = "turn:u:user")))
        val inline = questionInlines(items, listOf(card())) { TranscriptItem.Extra("question:${it.id}") { } }
        val merged = settleDelegations(mergeInlineAt(items, inline), listOf(card()), setOf("dec"))
        assertEquals(listOf("question:dec"), merged.map { it.key })
    }

    @Test fun findNeverMatchesADelegationRow() {
        val find = LocalChatFind()
        find.open(); find.update("Shovel", false, true)
        val marked = find.view(listOf(row("d", event("decided")), row("a", null, role = "assistant", body = "A bigger Shovel")))
        assertEquals(listOf("a"), marked?.matches?.map { it.message_id })
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w412dp-h870dp-night-xhdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class DelegationRowTest {
    @get:Rule val compose = createComposeRule()

    @Test fun rowIsQuietNamedAndFitsNarrowAndTabletWidths() {
        var width by mutableStateOf(280.dp)
        val long = event("returned", topic = "Which of the shovel sizes should the first playable build start with")
        compose.setContent { VerdeTheme { Box(Modifier.requiredWidth(width)) { DelegationRow(long) } } }
        for (w in listOf(280.dp, 900.dp)) {
            compose.runOnUiThread { width = w }
            val node = compose.onNodeWithTag("delegation-row").assert(hasContentDescription(delegationLabel(long))).assertHasNoClickAction()
            assertTrue(node.getUnclippedBoundsInRoot().let { it.right - it.left } <= w)
        }
    }
}

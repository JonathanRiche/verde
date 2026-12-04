package dev.verdeai.app

import dev.verdeai.core.*
import org.junit.Assert.*
import org.junit.Test

/** R8: inline notices stay where they happened, the compact live status, and reactions. */
class CompanionR8Test {
    private fun msg(id: String, role: String, at: Long?) = TranscriptItem.Message(ChatRow(id, role, body = id, created_at_ms = at))
    private fun tool(id: String, title: String, at: Long?, status: String = "completed") =
        ChatRow(id, "assistant", kind = "tool", body = "", created_at_ms = at, tool = ChatTool(id, "mcp", status, title = title, input = "{}"))

    @Test fun selfChipsStayAtTheirCollapsedToolGroupThroughLaterTurns() {
        // A tool call without a time, collapsed into a group, then two later turns.
        val group = TranscriptItem.ToolGroup(listOf(tool("t1", "verde.update_user", null), tool("t2", "verde.read", null)), false)
        val items = listOf(msg("u1", "user", 100), group, msg("a1", "assistant", 200),
            msg("u2", "user", 300), msg("a2", "assistant", 400), msg("u3", "user", 500), msg("a3", "assistant", null))
        val chip = selfChipsIn(items).single()
        assertNull(chip.atMs)
        val merged = mergeInlineAt(items, listOf(InlineAt(TranscriptItem.Extra("self:" + chip.rowId) {}, afterRowId = chip.rowId, atMs = chip.atMs)))
        assertEquals(listOf("r:u1", group.key, "self:t1", "r:a1", "r:u2", "r:a2", "r:u3", "r:a3"), merged.map { it.key })
        // Stable while a later turn streams (a Working item at the end) and after reopening (same rows).
        val streaming = items + TranscriptItem.Working(ChatTurn("tu", "running"), waitingApproval = false)
        assertEquals(2, mergeInlineAt(streaming, listOf(InlineAt(TranscriptItem.Extra("self:t1") {}, afterRowId = "t1"))).indexOfFirst { it.key == "self:t1" })
    }

    @Test fun anchoredChipsKeepChronologicalOrderAndFallBackToTime() {
        val items = listOf(msg("u1", "user", 100), TranscriptItem.Tool(tool("t1", "verde.update_soul", 150)), msg("a1", "assistant", 200),
            TranscriptItem.Tool(tool("t2", "verde.update_user", 250)), msg("a2", "assistant", 300))
        val extras = listOf(InlineAt(TranscriptItem.Extra("x1") {}, afterRowId = "t1"), InlineAt(TranscriptItem.Extra("x2") {}, afterRowId = "t2"),
            InlineAt(TranscriptItem.Extra("x3") {}, afterRowId = "gone", atMs = 210))
        assertEquals(listOf("r:u1", "r:t1", "x1", "r:a1", "x3", "r:t2", "x2", "r:a2"), mergeInlineAt(items, extras).map { it.key })
    }

    @Test fun theRunningTurnsToolsFoldIntoTheLiveStatus() {
        val working = TranscriptItem.Working(ChatTurn("tu", "running"), waitingApproval = false)
        val done = TranscriptItem.ToolGroup(listOf(tool("old1", "bash", 10), tool("old2", "read", 11)), false)
        val running = TranscriptItem.Tool(tool("new", "bash", 30, status = "running"))
        val items = listOf(msg("u1", "user", 1), done, msg("a1", "assistant", 20), msg("u2", "user", 25), running, working)
        val live = liveTurnSplit(items)
        // Finished turns keep their group; the running turn's tools live under the status.
        assertEquals(listOf("r:u1", done.key, "r:a1", "r:u2", "working"), live.items.map { it.key })
        assertEquals(listOf(running), live.hidden)
        assertEquals("Working…", liveStatusLabel(working, live.hidden))
        assertEquals("Thinking…", liveStatusLabel(working, emptyList()))
        assertEquals("Needs you", liveStatusLabel(working.copy(waitingApproval = true), live.hidden))
        // No turn running: nothing folds.
        assertEquals(items.dropLast(1), liveTurnSplit(items.dropLast(1)).items)
    }

    @Test fun needsYouJumpsToTheApprovalCard() {
        val approval = TranscriptItem.Approval(ChatApproval("tu", "call", "Run tests?", ""))
        assertTrue(approval.showsRow(approval.key))
        assertFalse(approval.showsRow("other"))
    }

    @Test fun reactionsToggleAndReadForTalkBack() {
        val mine = ReactionView("👍", 2, mine = true, reactors = listOf(Reactor("user"), Reactor("companion", "cmp_1", "Old")))
        val theirs = ReactionView("🎉", 1, mine = false, reactors = listOf(Reactor("companion", "cmp_2", "Pip")))
        assertFalse(reactionToggle(mine)) // tapping your own removes it
        assertTrue(reactionToggle(theirs))
        assertEquals("👍 2, including you, Juniper", reactionLabel(mine) { id -> "Juniper".takeIf { id == "cmp_1" } })
        assertEquals("🎉 1, including Pip", reactionLabel(theirs) { null })
        assertEquals(Reactor("companion", "cmp_2", "Pip"), companionAck(theirs))
        assertNull(companionAck(ReactionView("✅", 1, mine = true, reactors = listOf(Reactor("user")))))
        assertEquals(8, REACTION_EMOJI.size)
    }

    @Test fun rowReactionsComeFromTheCoreAndOnlyStoredRowsTakeThem() {
        val row = ChatRow("m1", "user", body = "hi", reactions = listOf(
            ChatReaction("\uD83D\uDC4D", 2, mine = true, reactors = listOf(ChatReactor("user"), ChatReactor("companion", "cmp_1", "Juniper"))),
            ChatReaction("\uD83D\uDD25", 0)))
        assertEquals(listOf(ReactionView("\uD83D\uDC4D", 2, true, listOf(Reactor("user"), Reactor("companion", "cmp_1", "Juniper")))), rowReactions(row))
        assertTrue(reactable(row))
        assertFalse(reactable(row.copy(id = "x-stream")))
        assertFalse(reactable(row.copy(id = "t1-tool-3")))
        assertFalse(reactable(row.copy(role = "system")))
        val json = CoreJson.parseToJsonElement(CoreJson.encodeToString(Event.serializer(), EventChatReact(now_ms = 1, wall_time_ms = 2, intent_id = "i",
            workspace_id = "w", thread_id = "t", message_id = "m1", emoji = "\uD83D\uDC4D", on = false))).toString()
        assertTrue(json.contains("\"type\":\"chat_react\"") && json.contains("\"on\":false"))
    }
}

package dev.verdeai.app

import dev.verdeai.core.ThreadSummary
import org.junit.After
import org.junit.Assert.*
import org.junit.Test

/** Changes-view Comment: picks, hunk ranges, target chat and the draft-only hand-off. Synthetic rows only. */
class DiffCommentTest {
    private fun row(kind: String, raw: String, old: Long?, new: Long?) =
        DiffRow(kind, raw, raw, old?.toULong(), new?.toULong(), emptyList(), emptyList())
    private val hunk = listOf(
        row("context", "keep", 10, 12), row("delete", "old value", 11, null),
        row("add", "new value", null, 13), row("add", "more", null, 14), row("meta", "\\ No newline at end of file", null, null),
    )

    @After fun clear() = CommentHandoff.clear()

    @Test fun picksQuoteUnifiedLinesAndBothSides() {
        val pick = diffPick(hunk, 1..5)!!
        assertEquals(" keep\n-old value\n+new value\n+more", pick.snippet)
        assertEquals(10L, pick.oldFirst); assertEquals(11L, pick.oldLast)
        assertEquals(12L, pick.newFirst); assertEquals(14L, pick.newLast)
        val deletion = diffPick(hunk, 2..2)!!
        assertEquals("-old value", deletion.snippet)
        assertNull(deletion.newFirst)
        assertEquals(11L, deletion.oldFirst)
        assertNull(diffPick(hunk, 5..5))
        assertNull(diffPick(emptyList(), 1..2))
    }

    @Test fun hunkCommentsQuoteChangesWithThreeContextLines() {
        val context = (1..10).map { row("context", "c$it", it.toLong(), it.toLong()) }
        val wide = DiffFileModel(false, listOf(
            DiffHunkModel("@@ -1,2 +1,2 @@", listOf(row("context", "a", 1, 1), row("context", "b", 2, 2))),
            DiffHunkModel("@@ -1,21 +1,21 @@", context + row("add", "x", null, 11) + context),
        ), 2)
        assertNull(hunkCommentRange(wide, 0))
        // Second hunk starts at position 3; its change is its 11th row (position 13).
        assertEquals(10..16, hunkCommentRange(wide, 1))
        assertNull(hunkCommentRange(wide, 2))
    }

    @Test fun commentsGoToTheTargetElseTheFirstAskTarget() {
        fun t(id: String, at: Long, open: Boolean = true, archived: Boolean = false) =
            ThreadSummary("ws", id, id, "codex", null, null, open = open, archived = archived, last_activity_at_ms = at, status = "idle", history_bucket = "Today")
        val threads = listOf(t("old", 1, open = false), t("recent", 5), t("gone", 9, archived = true))
        assertEquals("old", commentChat("old", threads))
        assertEquals("recent", commentChat("gone", threads))
        assertEquals("recent", commentChat("missing", threads))
        assertEquals("recent", commentChat(null, threads))
        assertNull(commentChat(null, emptyList()))
    }

    @Test fun handoffAppendsLikeTheCoreFormatter() {
        assertEquals("About", appendDraftText("", "About"))
        assertEquals("Note\nAbout", appendDraftText("Note", "About"))
        assertEquals("Note\nAbout", appendDraftText("Note\n", "About"))
        CommentHandoff.put("h", "ws", "t", "About a")
        CommentHandoff.put("h", "ws", "t", "About b")
        assertNull(CommentHandoff.take("other", "ws", "t"))
        assertEquals("About a\nAbout b", CommentHandoff.take("h", "ws", "t"))
        assertNull(CommentHandoff.take("h", "ws", "t"))
    }
}

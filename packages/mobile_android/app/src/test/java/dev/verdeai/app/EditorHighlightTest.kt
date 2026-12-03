package dev.verdeai.app

import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.graphics.Color
import dev.verdeai.core.RenderSpan
import org.junit.Assert.assertEquals
import org.junit.Test

/** Editor syntax colours: byte-to-UTF-16 conversion and keeping colours in place while typing. */
class EditorHighlightTest {
    private val text = "const a = \"x\"; // hi"
    private val spans = listOf(EditSpan(0, 5, "keyword"), EditSpan(10, 13, "string"), EditSpan(15, 20, "comment"))

    @Test
    fun coreByteSpansBecomeUtf16() {
        // "é" is two UTF-8 bytes but one UTF-16 unit, so the keyword after it starts one earlier.
        val s = "é const"
        val converted = editSpans(s, listOf(RenderSpan(3uL, 8uL, "keyword")))
        assertEquals(listOf(EditSpan(2, 7, "keyword")), converted)
    }

    @Test
    fun typingShiftsLaterColoursAndDropsOnlyTheEditedSpan() {
        // Insert "bc" inside the string: the keyword stays, the string goes plain, the comment shifts by 2.
        val typed = "const a = \"xbc\"; // hi"
        assertEquals(listOf(EditSpan(0, 5, "keyword"), EditSpan(17, 22, "comment")), shiftSpans(spans, text, typed))
    }

    @Test
    fun deletingBeforeColoursShiftsThemBack() {
        val typed = "const = \"x\"; // hi" // removed "a "
        assertEquals(listOf(EditSpan(0, 5, "keyword"), EditSpan(8, 11, "string"), EditSpan(13, 18, "comment")), shiftSpans(spans, text, typed))
    }

    @Test
    fun unchangedTextKeepsEverySpan() {
        assertEquals(spans, shiftSpans(spans, text, text))
    }

    @Test
    fun transformationColoursTheTypedTextWithoutMovingTheCursor() {
        val style = SpanStyle(color = Color.Red)
        val out = DraftHighlight(DraftSpans(text, spans)) { if (it == "keyword") style else null }
            .filter(AnnotatedString("const b = \"x\"; // hi"))
        assertEquals(listOf(0 to 5), out.text.spanStyles.map { it.start to it.end })
        assertEquals(7, out.offsetMapping.originalToTransformed(7))
    }

    @Test
    fun largeFilesSplitIntoWholeLinePiecesWithByteOffsets() {
        val text = "aaaa\nbé\ncccc\nd"
        // Lines are 5, 4 ("bé\n" is 4 UTF-8 bytes), 5 and 1 bytes; 9-byte pieces keep whole lines.
        val chunks = highlightChunks(text, maxBytes = 9)
        assertEquals(listOf("aaaa\nbé\n", "cccc\nd"), chunks.map { it.text })
        assertEquals(listOf(0uL, 9uL), chunks.map { it.base })
        assertEquals(text, chunks.joinToString("") { it.text })
        // A single line over the budget is its own piece, never split mid-line.
        assertEquals(listOf("x\n", "yyyyyyyyyyyy\n", "z"), highlightChunks("x\nyyyyyyyyyyyy\nz", maxBytes = 4).map { it.text })
        assertEquals(emptyList<HighlightChunk>(), highlightChunks(""))
    }
}

package dev.verdeai.app

import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.input.OffsetMapping
import androidx.compose.ui.text.input.TransformedText
import androidx.compose.ui.text.input.VisualTransformation
import dev.verdeai.core.RenderSpan

/** A highlight span in UTF-16 indices of the text it was computed for. */
internal data class EditSpan(val start: Int, val end: Int, val kind: String)

/** Highlight spans for the editor and the exact text they were computed for. */
internal data class DraftSpans(val text: String, val spans: List<EditSpan>) {
    companion object { val Empty = DraftSpans("", emptyList()) }
}

/** Converts the core's UTF-8 byte spans for [text] to UTF-16 indices. */
internal fun editSpans(text: String, spans: List<RenderSpan>): List<EditSpan> {
    if (spans.isEmpty()) return emptyList()
    val map = utf8ToUtf16(text)
    val last = (map.size - 1).toULong()
    return spans.mapNotNull { span ->
        val start = map[span.start.coerceAtMost(last).toInt()]
        val end = map[span.end.coerceAtMost(last).toInt()]
        if (end > start) EditSpan(start, end, span.kind) else null
    }
}

/**
 * Carries [spans] computed for [old] over to [new] while the next highlight is pending: text before
 * and after the edited stretch keeps its colours (shifted by the length change), and spans that
 * touch the edit go plain until the core re-highlights.
 */
internal fun shiftSpans(spans: List<EditSpan>, old: String, new: String): List<EditSpan> {
    if (old == new || spans.isEmpty()) return spans
    val max = minOf(old.length, new.length)
    var prefix = 0
    while (prefix < max && old[prefix] == new[prefix]) prefix++
    var suffix = 0
    while (suffix < max - prefix && old[old.length - 1 - suffix] == new[new.length - 1 - suffix]) suffix++
    val oldEnd = old.length - suffix
    val delta = new.length - old.length
    return spans.mapNotNull { span ->
        when {
            span.end <= prefix -> span
            span.start >= oldEnd -> span.copy(start = span.start + delta, end = span.end + delta)
            else -> null
        }
    }
}

/** Colours the editor's text with [highlight], shifted onto whatever is currently typed. */
internal class DraftHighlight(
    private val highlight: DraftSpans,
    private val color: (String) -> SpanStyle?,
) : VisualTransformation {
    override fun filter(text: AnnotatedString): TransformedText {
        val raw = text.text
        val spans = shiftSpans(highlight.spans, highlight.text, raw)
        if (spans.isEmpty()) return TransformedText(text, OffsetMapping.Identity)
        val styled = AnnotatedString.Builder(text).apply {
            for (span in spans) {
                val style = color(span.kind) ?: continue
                val end = minOf(span.end, raw.length)
                if (end > span.start) addStyle(style, span.start, end)
            }
        }.toAnnotatedString()
        return TransformedText(styled, OffsetMapping.Identity)
    }

    override fun equals(other: Any?) = other is DraftHighlight && other.highlight == highlight && other.color === color
    override fun hashCode() = highlight.hashCode()
}

/** UTF-8 bytes per highlight request: well under the core's 64 KiB text budget even after JSON escaping. */
internal const val HIGHLIGHT_CHUNK_BYTES = 30 * 1024

/** Largest text (UTF-16 units) highlighted at all, in [HIGHLIGHT_CHUNK_BYTES] pieces. */
internal const val MAX_FILE_HIGHLIGHT_CHARS = 1024 * 1024

/** A piece of a file sent to the core on its own: [base] is its UTF-8 byte offset in the file. */
internal data class HighlightChunk(val base: ULong, val text: String)

/**
 * Splits [text] into whole-line pieces of at most [maxBytes] UTF-8 bytes (a longer single line is
 * its own piece), so files over the core's budget are highlighted piece by piece. Line-based
 * languages color exactly as in one call; a tree-sitter language loses only context that spans a cut.
 */
internal fun highlightChunks(text: String, maxBytes: Int = HIGHLIGHT_CHUNK_BYTES): List<HighlightChunk> {
    val out = ArrayList<HighlightChunk>()
    var chunkStart = 0
    var chunkBytes = 0
    var base = 0L
    var i = 0
    while (i < text.length) {
        // One line, newline included.
        val lineEnd = text.indexOf('\n', i).let { if (it < 0) text.length else it + 1 }
        var lineBytes = 0
        var j = i
        while (j < lineEnd) {
            val cp = text.codePointAt(j)
            lineBytes += when { cp < 0x80 -> 1; cp < 0x800 -> 2; cp < 0x10000 -> 3; else -> 4 }
            j += Character.charCount(cp)
        }
        if (chunkBytes > 0 && chunkBytes + lineBytes > maxBytes) {
            out += HighlightChunk(base.toULong(), text.substring(chunkStart, i))
            base += chunkBytes
            chunkStart = i
            chunkBytes = 0
        }
        chunkBytes += lineBytes
        i = lineEnd
    }
    if (chunkBytes > 0) out += HighlightChunk(base.toULong(), text.substring(chunkStart))
    return out
}

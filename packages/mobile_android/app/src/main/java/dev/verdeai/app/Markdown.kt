package dev.verdeai.app

import android.animation.ValueAnimator
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.conflate

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowRight
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowLeft
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.animateScrollBy
import kotlinx.coroutines.launch
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.*
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import dev.verdeai.core.*

/**
 * Block model built from the core's K-11 markdown AST. There is deliberately no Kotlin markdown
 * parser: when the core cannot render a body (too large, query failure) the source is shown as text.
 */
internal sealed interface MdBlock {
    data class Paragraph(val text: AnnotatedString) : MdBlock
    data class Heading(val level: Int, val text: AnnotatedString) : MdBlock
    data class Bullets(val ordered: Boolean, val items: List<List<MdBlock>>) : MdBlock
    data class Quote(val blocks: List<MdBlock>) : MdBlock
    data class Code(val code: String, val language: String?, val search: List<AnnotatedString.Range<SpanStyle>> = emptyList()) : MdBlock
    data object Rule : MdBlock
    data class Table(val rows: List<List<AnnotatedString>>) : MdBlock
}

internal data class MdStyle(val link: Color, val codeBackground: Color, val codeForeground: Color = link)

/** K-11 `highlight` queries for code blocks; the transcript and the file viewer (D-12) supply one. */
internal interface HighlightSource {
    fun cachedHighlight(code: String, language: String): RenderResult<List<RenderSpan>>?
    suspend fun highlight(code: String, language: String): RenderResult<List<RenderSpan>>
    suspend fun highlightStreaming(code: String, language: String): RenderResult<List<RenderSpan>> = highlight(code, language)
}

internal interface MarkdownSource : HighlightSource {
    /** Set by chats, whose linked images and videos get previews. */
    val mediaOrigin: MediaOrigin? get() = null
    fun cachedMarkdown(text: String): RenderResult<List<MarkdownNode>>?
    suspend fun markdown(text: String): RenderResult<List<MarkdownNode>>
    suspend fun markdownStreaming(text: String): RenderResult<List<MarkdownNode>> = markdown(text)
}

/** Only the link schemes the core admits are ever made tappable. */
internal fun safeLinkUrl(url: String?): String? {
    val value = url?.trim() ?: return null
    val scheme = value.substringBefore(':', "").lowercase()
    return value.takeIf { scheme == "http" || scheme == "https" || scheme == "mailto" }
}

internal fun citationLabel(citation: FileCitation) = basename(citation.path) +
    (citation.line?.let { line -> ":$line" + (citation.end_line?.takeIf { it > line }?.let { "-$it" } ?: "") } ?: "")

internal fun markdownBlocks(
    nodes: List<MarkdownNode>,
    style: MdStyle,
    onCitation: (FileCitation) -> Unit,
    onMention: (MentionRef) -> Unit = {},
): List<MdBlock> {
    val out = ArrayList<MdBlock>()
    for (node in nodes) block(node, style, onCitation, onMention, out)
    return out
}

private fun block(
    node: MarkdownNode,
    style: MdStyle,
    onCitation: (FileCitation) -> Unit,
    onMention: (MentionRef) -> Unit,
    out: MutableList<MdBlock>,
) {
    when (node.kind) {
        "document" -> node.children.forEach { block(it, style, onCitation, onMention, out) }
        "paragraph" -> out.add(MdBlock.Paragraph(inline(node.children, style, onCitation, onMention)))
        "heading" -> out.add(MdBlock.Heading((node.level ?: 1).coerceIn(1, 6), inline(node.children, style, onCitation, onMention)))
        "list" -> out.add(MdBlock.Bullets(node.ordered == true, node.children.map { item ->
            val blocks = ArrayList<MdBlock>()
            if (item.kind == "item") item.children.forEach { block(it, style, onCitation, onMention, blocks) } else block(item, style, onCitation, onMention, blocks)
            blocks
        }))
        "quote" -> out.add(MdBlock.Quote(markdownBlocks(node.children, style, onCitation, onMention)))
        "code_block" -> out.add(MdBlock.Code(node.text ?: "", node.language?.takeIf { it.isNotBlank() }))
        "thematic_break" -> out.add(MdBlock.Rule)
        "table" -> out.add(MdBlock.Table(node.children.filter { it.kind == "table_row" }.map { row ->
            row.children.map { cell -> inline(cell.children, style, onCitation, onMention) }
        }))
        // Inline content at block level (e.g. a bare image) becomes its own paragraph.
        else -> out.add(MdBlock.Paragraph(inline(listOf(node), style, onCitation, onMention)))
    }
}

private fun inline(
    nodes: List<MarkdownNode>,
    style: MdStyle,
    onCitation: (FileCitation) -> Unit,
    onMention: (MentionRef) -> Unit,
): AnnotatedString =
    buildAnnotatedString { nodes.forEach { appendInline(it, style, onCitation, onMention) } }

private fun AnnotatedString.Builder.appendInline(
    node: MarkdownNode,
    style: MdStyle,
    onCitation: (FileCitation) -> Unit,
    onMention: (MentionRef) -> Unit,
) {
    fun children() = node.children.forEach { appendInline(it, style, onCitation, onMention) }
    val linkStyles = TextLinkStyles(SpanStyle(color = style.link, textDecoration = TextDecoration.Underline))
    val mentionBackground = if (style.link != Color.Unspecified) style.link.copy(alpha = 0.14f) else Color.Unspecified
    val mentionLinkStyles = TextLinkStyles(SpanStyle(color = style.link, fontWeight = FontWeight.Medium, background = mentionBackground))
    when (node.kind) {
        "text" -> append(node.text ?: "")
        "emphasis" -> withStyle(SpanStyle(fontStyle = FontStyle.Italic)) { children() }
        "strong" -> withStyle(SpanStyle(fontWeight = FontWeight.Bold)) { children() }
        "strike" -> withStyle(SpanStyle(textDecoration = TextDecoration.LineThrough)) { children() }
        "code" -> {
            val code = SpanStyle(fontFamily = VerdeMono, color = style.codeForeground, background = style.codeBackground)
            val citation = node.citation
            if (citation == null) withStyle(code) { append(node.text ?: "") }
            else withLink(LinkAnnotation.Clickable("citation", TextLinkStyles(code.merge(SpanStyle(color = style.link, textDecoration = TextDecoration.Underline)))) { onCitation(citation) }) {
                append(node.text ?: "")
            }
        }
        "line_break" -> append('\n')
        "link" -> {
            val mention = node.mention
            val citation = node.citation
            val url = safeLinkUrl(node.url)
            when {
                mention != null -> withLink(LinkAnnotation.Clickable("mention", mentionLinkStyles) { onMention(mention) }) {
                    append(node.text ?: "@${mention.title}")
                }
                citation != null -> withLink(LinkAnnotation.Clickable("citation", linkStyles) { onCitation(citation) }) {
                    if (node.children.isEmpty()) append(citationLabel(citation)) else children()
                }
                url != null -> withLink(LinkAnnotation.Url(url, linkStyles)) { children() }
                else -> withStyle(SpanStyle(textDecoration = TextDecoration.Underline)) { children() }
            }
        }
        // Remote images are never fetched; the alt text stands in.
        "image" -> withStyle(SpanStyle(fontStyle = FontStyle.Italic)) {
            append("[image")
            if (node.children.isNotEmpty()) { append(": "); children() }
            append("]")
        }
        else -> children()
    }
}

// ---- Plain text (iOS `markdownPlainText`) ----

/** Rendered blocks as plain text (no markdown syntax): what Select text and Reply quote. */
internal fun markdownPlainText(blocks: List<MdBlock>): String =
    blocks.map(::plainBlock).filter { it.isNotEmpty() }.joinToString("\n\n")

/** The core's markdown AST as the text the user sees (styles and link targets are irrelevant here). */
internal fun markdownNodesPlainText(nodes: List<MarkdownNode>): String =
    markdownPlainText(markdownBlocks(nodes, MdStyle(Color.Unspecified, Color.Unspecified), onCitation = {}))

internal fun plainBlock(block: MdBlock): String = when (block) {
    is MdBlock.Paragraph -> block.text.text
    is MdBlock.Heading -> block.text.text
    is MdBlock.Bullets -> block.items.mapIndexed { index, item ->
        (if (block.ordered) "${index + 1}. " else "\u2022 ") + plainItem(item)
    }.joinToString("\n")
    is MdBlock.Quote -> markdownPlainText(block.blocks)
    is MdBlock.Code -> block.code.removeSuffix("\n")
    MdBlock.Rule -> ""
    is MdBlock.Table -> block.rows.joinToString("\n") { row -> row.joinToString("\t") { it.text } }
}

/** One list item's text, without its bullet or number (the marker isn't part of what is quoted). */
internal fun plainItem(item: List<MdBlock>): String = markdownPlainText(item).replace("\n\n", "\n")

// ---- Per-block long-press (Reply to one block) ----

/** A long-pressed block of a message: its kind ("paragraph", "list item", …) for the menu, and its visible text. */
internal data class BlockQuote(val kind: String, val text: String)

/**
 * Provided by a message row: a long-press on one of its top-level blocks (paragraph, heading,
 * list item, quote, code block, table) names that block, then opens the row's menu. Null
 * everywhere else (file viewer, Select text), where blocks take no long-press of their own.
 */
internal val LocalBlockPress = compositionLocalOf<((BlockQuote) -> Unit)?> { null }

/** Long-press here reports [quote] to the enclosing message row; nothing when no row asks. */
@Composable
private fun Modifier.blockPress(kind: String, text: () -> String): Modifier {
    val press = LocalBlockPress.current ?: return this
    val latest by rememberUpdatedState(text)
    return longPressMenu("Message actions") { press(BlockQuote(kind, latest().trim())) }
}

/**
 * Maps every UTF-8 byte offset of [text] to its UTF-16 index (continuation bytes map to the start
 * of their character), so K-11 byte spans can style a Kotlin string.
 */
internal fun utf8ToUtf16(text: String): IntArray {
    var bytes = 0
    var i = 0
    while (i < text.length) { val cp = text.codePointAt(i); bytes += utf8Length(cp); i += Character.charCount(cp) }
    val out = IntArray(bytes + 1)
    var b = 0
    i = 0
    while (i < text.length) {
        val cp = text.codePointAt(i)
        repeat(utf8Length(cp)) { out[b++] = i }
        i += Character.charCount(cp)
    }
    out[b] = text.length
    return out
}

private fun utf8Length(cp: Int) = when { cp < 0x80 -> 1; cp < 0x800 -> 2; cp < 0x10000 -> 3; else -> 4 }

internal fun highlighted(code: String, spans: List<RenderSpan>, color: (String) -> SpanStyle?): AnnotatedString {
    if (spans.isEmpty()) return AnnotatedString(code)
    val map = utf8ToUtf16(code)
    val last = map.size - 1
    return buildAnnotatedString {
        append(code)
        for (span in spans) {
            val style = color(span.kind) ?: continue
            val start = map[span.start.coerceAtMost(last.toULong()).toInt()]
            val end = map[span.end.coerceAtMost(last.toULong()).toInt()]
            if (end > start) addStyle(style, start, end)
        }
    }
}

@Composable
internal fun tokenStyle(): (String) -> SpanStyle? {
    val c = MaterialTheme.colorScheme
    val palette = VerdeColors
    return remember(c, palette) {
        { kind ->
            when (kind) {
                "keyword" -> SpanStyle(color = palette.Heading1, fontWeight = FontWeight.SemiBold)
                "string" -> SpanStyle(color = palette.DiffAdd)
                "number", "constant_name" -> SpanStyle(color = palette.Heading1)
                "comment" -> SpanStyle(color = c.outline, fontStyle = FontStyle.Italic)
                "type_name" -> SpanStyle(color = c.tertiary)
                "function_name" -> SpanStyle(color = palette.Accent)
                "property_name" -> SpanStyle(color = c.secondary)
                "operator", "punctuation" -> SpanStyle(color = c.onSurfaceVariant)
                else -> null
            }
        }
    }
}

internal const val MARKDOWN_TAG = "markdown"
internal const val PLAIN_TAG = "plain-text"

/** Renders [text] from the core's markdown AST, falling back to the literal source. */
@Composable
internal fun MarkdownText(
    text: String,
    model: MarkdownSource,
    onCitation: (FileCitation) -> Unit,
    modifier: Modifier = Modifier,
    streaming: Boolean = false,
    onMention: (MentionRef) -> Unit = {},
    previews: Boolean = true,
) {
    val find = LocalFindHighlight.current
    if (!streaming) {
        val latestText by rememberUpdatedState(text)
        // Let one parse finish, then take the newest body. Restarting on every delta
        // leaves obsolete native queries ahead of input and may starve rendering.
        val result by produceState(model.cachedMarkdown(text), model) {
            snapshotFlow { latestText }.conflate().collect { value = model.markdown(it) }
        }
        val nodes = result?.value
        if (nodes == null) {
            // Pending (first frame) or unrenderable: the source text, never re-parsed in Kotlin.
            Text(findText(text), modifier.testTag(PLAIN_TAG), style = MaterialTheme.typography.bodyMedium)
            return
        }
        val colors = MaterialTheme.colorScheme
        val callback by rememberUpdatedState(onCitation)
        val mentionCallback by rememberUpdatedState(onMention)
        // S3: inline code is one neutral token (surfaceVariant fill, onSurface text) on every platform.
        val parsed = remember(nodes, colors) {
            markdownBlocks(nodes, MdStyle(colors.primary, colors.surfaceVariant, colors.onSurface), { callback(it) }, { mentionCallback(it) })
        }
        val blocks = remember(parsed, find) { parsed.withFind(find) }
        val origin = model.mediaOrigin.takeIf { previews }
        val media = remember(nodes, origin) { if (origin == null) emptyList() else mediaCitations(nodes) }
        if (origin == null || media.isEmpty()) MarkdownBlocks(blocks, model, modifier.testTag(MARKDOWN_TAG))
        else Column(modifier) {
            MarkdownBlocks(blocks, model, Modifier.testTag(MARKDOWN_TAG))
            MediaPreviewStrip(media, origin, text.hashCode())
        }
        return
    }

    // Streaming path: preserve instant first text and warm reopens (initial mount shows full
    // existing text), then ease subsequent delta bursts at display refresh rate using Desktop's
    // exponential curve, splitting settled paragraphs (LRU cached) from the live trailing block.
    val latestText by rememberUpdatedState(text)
    val animatorsEnabled = remember { runCatching { ValueAnimator.areAnimatorsEnabled() }.getOrDefault(true) }
    var revealedLen by remember { mutableIntStateOf(text.length) }
    if (!animatorsEnabled || revealedLen > text.length) {
        revealedLen = text.length
    }
    LaunchedEffect(animatorsEnabled, text.length > revealedLen) {
        if (!animatorsEnabled) {
            revealedLen = latestText.length
            return@LaunchedEffect
        }
        var lastFrameNs = 0L
        while (revealedLen < latestText.length) {
            withFrameNanos { frameNs ->
                val dtMs = if (lastFrameNs == 0L) 16f else ((frameNs - lastFrameNs) / 1_000_000f)
                lastFrameNs = frameNs
                val target = latestText.length
                revealedLen = if (revealedLen > target) target else streamRevealStep(revealedLen, target, dtMs)
            }
        }
    }

    val visible = remember(text, revealedLen) {
        if (revealedLen >= text.length) text else text.substring(0, utf16SafeBoundary(text, revealedLen))
    }
    val (stablePrefix, activeTail) = remember(visible) { splitStreamingMarkdown(visible) }
    val latestStable by rememberUpdatedState(stablePrefix)
    val latestTail by rememberUpdatedState(activeTail)

    val stableResult by produceState<Pair<String, RenderResult<List<MarkdownNode>>>?>(
        if (stablePrefix.isEmpty()) null else model.cachedMarkdown(stablePrefix)?.let { stablePrefix to it },
        model,
    ) {
        snapshotFlow { latestStable }.conflate().collect { prefix ->
            value = if (prefix.isEmpty()) null else prefix to model.markdown(prefix)
        }
    }
    val tailResult by produceState<RenderedStreamingTail?>(
        if (activeTail.isEmpty()) null else model.cachedMarkdown(activeTail)?.let { RenderedStreamingTail(stablePrefix, activeTail, it) },
        model,
    ) {
        snapshotFlow { latestStable to latestTail }.conflate().collect { (prefix, tail) ->
            value = if (tail.isEmpty()) null else RenderedStreamingTail(prefix, tail, model.markdownStreaming(tail))
        }
    }

    val currentStable = if (stablePrefix.isEmpty()) null else model.cachedMarkdown(stablePrefix) ?: stableResult?.takeIf { it.first == stablePrefix }?.second
    // The tail grows faster than it renders: under the same prefix an older render of it stays valid.
    val renderedTail = tailResult?.takeIf { it.prefix == stablePrefix && (it.result.value != null || it.text == activeTail) }
    val currentTail = if (activeTail.isEmpty()) null else model.cachedMarkdown(activeTail) ?: renderedTail?.result
    val stableFailed = stablePrefix.isNotEmpty() && currentStable != null && currentStable.value == null
    val tailFailed = activeTail.isNotEmpty() && currentTail != null && currentTail.value == null
    val lastRendered = remember(model) { RenderedStreamingNodes() }

    if (stableFailed || tailFailed) {
        Text(findText(visible), modifier.testTag(PLAIN_TAG), style = MaterialTheme.typography.bodyMedium)
        return
    }
    val stableReady = stablePrefix.isEmpty() || currentStable?.value != null
    val tailReady = activeTail.isEmpty() || currentTail?.value != null
    val displayStable: List<MarkdownNode>
    val displayTail: List<MarkdownNode>
    if (stableReady && tailReady) {
        displayStable = currentStable?.value.orEmpty()
        displayTail = currentTail?.value.orEmpty()
        lastRendered.stable = displayStable
        lastRendered.tail = displayTail
        lastRendered.hasValue = true
    } else if (lastRendered.hasValue) {
        displayStable = lastRendered.stable
        displayTail = lastRendered.tail
    } else {
        Text(findText(visible), modifier.testTag(PLAIN_TAG), style = MaterialTheme.typography.bodyMedium)
        return
    }
    val colors = MaterialTheme.colorScheme
    val callback by rememberUpdatedState(onCitation)
    val mentionCallback by rememberUpdatedState(onMention)
    val style = remember(colors) { MdStyle(colors.primary, colors.surfaceVariant, colors.onSurface) }
    val stableBlocks = remember(displayStable, style) {
        if (displayStable.isEmpty()) emptyList() else markdownBlocks(displayStable, style, { callback(it) }, { mentionCallback(it) })
    }
    val tailBlocks = remember(displayTail, style) {
        if (displayTail.isEmpty()) emptyList() else markdownBlocks(displayTail, style, { callback(it) }, { mentionCallback(it) })
    }
    Column(modifier.testTag(MARKDOWN_TAG), verticalArrangement = Arrangement.spacedBy(6.dp)) {
        val styled = remember(stableBlocks, tailBlocks, find) { (stableBlocks + tailBlocks).withFind(find) }
        styled.forEachIndexed { index, block -> MdBlockView(block, model, streaming = index >= stableBlocks.size) }
    }
}

/** A tail render with the settled prefix and the tail text it belongs to. */
private class RenderedStreamingTail(val prefix: String, val text: String, val result: RenderResult<List<MarkdownNode>>)

private class RenderedStreamingNodes(
    var stable: List<MarkdownNode> = emptyList(),
    var tail: List<MarkdownNode> = emptyList(),
    var hasValue: Boolean = false,
)

@Composable
internal fun MarkdownBlocks(blocks: List<MdBlock>, model: HighlightSource, modifier: Modifier = Modifier, streaming: Boolean = false) {
    Column(modifier, verticalArrangement = Arrangement.spacedBy(6.dp)) {
        blocks.forEach { MdBlockView(it, model, streaming) }
    }
}

@Composable
private fun MdBlockView(block: MdBlock, model: HighlightSource, streaming: Boolean = false) {
    val type = MaterialTheme.typography
    when (block) {
        is MdBlock.Paragraph -> Text(block.text, Modifier.blockPress("paragraph") { block.text.text }, style = type.bodyMedium)
        // S15: headings use the body family (semibold, onSurface), as on iOS; the display face is for app titles.
        is MdBlock.Heading -> Text(block.text, Modifier.semantics { heading() }.blockPress("heading") { block.text.text }, color = MaterialTheme.colorScheme.onSurface,
            style = androidx.compose.ui.text.TextStyle(fontFamily = VerdeSans, fontWeight = FontWeight.SemiBold,
                fontSize = when (block.level) { 1 -> 20.sp; 2 -> 18.sp; 3 -> 16.sp; else -> 15.sp },
                lineHeight = when (block.level) { 1 -> 26.sp; 2 -> 24.sp; 3 -> 22.sp; else -> 21.sp }))
        is MdBlock.Bullets -> Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
            block.items.forEachIndexed { index, item ->
                // Each item is one block: what it contains (paragraphs, nested lists) takes no press of its own.
                Row(Modifier.blockPress("list item") { plainItem(item) }) {
                    Text(if (block.ordered) "${index + 1}." else "\u2022", Modifier.widthIn(min = 20.dp), style = type.bodyMedium)
                    CompositionLocalProvider(LocalBlockPress provides null) { MarkdownBlocks(item, model, Modifier.weight(1f), streaming) }
                }
            }
        }
        is MdBlock.Quote -> Row(Modifier.blockPress("quote") { markdownPlainText(block.blocks) }.height(IntrinsicSize.Min)) {
            Box(Modifier.width(3.dp).fillMaxHeight().background(MaterialTheme.colorScheme.outlineVariant))
            CompositionLocalProvider(LocalBlockPress provides null) { MarkdownBlocks(block.blocks, model, Modifier.padding(start = 8.dp).weight(1f), streaming) }
        }
        is MdBlock.Code -> Box(Modifier.blockPress("code block") { plainBlock(block) }) { CodeBlock(block.code, block.language, model, streaming, block.search) }
        MdBlock.Rule -> HorizontalDivider()
        is MdBlock.Table -> Box(Modifier.blockPress("table") { plainBlock(block) }) { MarkdownTable(block.rows) }
    }
}

internal const val MARKDOWN_TABLE_TAG = "markdown-table"
private val TABLE_MIN_COLUMN = 72.dp
private val TABLE_MAX_COLUMN = 240.dp
private val TABLE_CELL_PADDING = 8.dp

/**
 * S3: a rounded container that never clips its border; columns take their content's width
 * (within bounds, wrapping beyond the maximum) and the grid scrolls sideways with an edge fade.
 */
@Composable
private fun MarkdownTable(rows: List<List<AnnotatedString>>) {
    val type = MaterialTheme.typography
    val colors = MaterialTheme.colorScheme
    val measurer = rememberTextMeasurer()
    val density = LocalDensity.current
    val columns = rows.maxOfOrNull { it.size } ?: 0
    val widths = remember(rows, type, density) {
        List(columns) { c ->
            val widest = rows.withIndex().maxOfOrNull { (r, row) ->
                val cell = row.getOrNull(c) ?: return@maxOfOrNull 0
                measurer.measure(cell, if (r == 0) type.labelLarge else type.bodySmall, softWrap = false).size.width
            } ?: 0
            with(density) { widest.toDp() + TABLE_CELL_PADDING * 2 + 1.dp }.coerceIn(TABLE_MIN_COLUMN, TABLE_MAX_COLUMN)
        }
    }
    val scroll = rememberScrollState()
    val shape = RoundedCornerShape(8.dp)
    val container = VerdeColors.Assistant
    Column {
    Box(Modifier.fillMaxWidth().clip(shape).border(1.dp, colors.outlineVariant, shape).testTag(MARKDOWN_TABLE_TAG)) {
        Column(Modifier.horizontalEdgeFade(scroll, container, 48.dp).horizontalScroll(scroll)) {
            rows.forEachIndexed { index, row ->
                Row(if (index == 0) Modifier.background(colors.surfaceVariant) else Modifier) {
                    widths.forEachIndexed { c, width ->
                        Text(row.getOrNull(c) ?: AnnotatedString(""), Modifier.width(width).padding(TABLE_CELL_PADDING),
                            style = if (index == 0) type.labelLarge else type.bodySmall)
                    }
                }
                if (index < rows.size - 1) HorizontalDivider(Modifier.width(widths.fold(0.dp) { a, w -> a + w }), color = colors.outlineVariant)
            }
        }
    }
    // A3-3: the hint sits under the table, outside every cell, and keeps its height while you scroll.
    ScrollMoreHint(scroll, Modifier.align(Alignment.End))
    }
}

internal const val SCROLL_MORE_TAG = "scroll-more"

/**
 * A2-3/A3-3: under a table that overflows sideways, "More columns ›" scrolls on (or "‹ First
 * columns" once at the end). The line stays while the table overflows, so scrolling never shifts it.
 */
@Composable
internal fun ScrollMoreHint(scroll: androidx.compose.foundation.ScrollState, modifier: Modifier = Modifier) {
    if (scroll.maxValue <= 0) return
    val scope = rememberCoroutineScope()
    val forward = scroll.canScrollForward
    TextButton(onClick = { scope.launch { if (forward) scroll.animateScrollBy(scroll.viewportSize * .8f) else scroll.animateScrollTo(0) } },
        modifier = modifier.testTag(SCROLL_MORE_TAG), contentPadding = PaddingValues(horizontal = 8.dp)) {
        if (!forward) Icon(Icons.AutoMirrored.Filled.KeyboardArrowLeft, contentDescription = null, modifier = Modifier.size(18.dp))
        Text(if (forward) "More columns" else "First columns", style = MaterialTheme.typography.labelMedium)
        if (forward) Icon(Icons.AutoMirrored.Filled.KeyboardArrowRight, contentDescription = null, modifier = Modifier.size(18.dp))
    }
}

internal const val CODE_BLOCK_TAG = "code-block"

@Composable
internal fun CodeBlock(code: String, language: String?, model: HighlightSource, streaming: Boolean = false, search: List<AnnotatedString.Range<SpanStyle>> = emptyList()) {
    @Suppress("DEPRECATION") val clipboard = LocalClipboardManager.current
    val latestCode by rememberUpdatedState(code)
    val latestStreaming by rememberUpdatedState(streaming)
    val spans by produceState(language?.let { model.cachedHighlight(code, it) }, language, model) {
        val lang = language ?: run { value = null; return@produceState }
        snapshotFlow { latestCode to latestStreaming }.conflate().collect { (src, live) ->
            if (live) {
                value = model.highlightStreaming(src, lang)
                delay(120)
            } else {
                value = model.highlight(src, lang)
            }
        }
    }
    val style = tokenStyle()
    // Spans index the exact code the core highlighted; only the trailing newline is dropped for display.
    val text = remember(code, spans, style, search) {
        val builder = AnnotatedString.Builder(highlighted(code, spans?.value.orEmpty(), style))
        search.forEach { builder.addStyle(it.item, it.start, it.end) }
        val styled = builder.toAnnotatedString()
        if (code.endsWith("\n")) styled.subSequence(0, code.length - 1) else styled
    }
    Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(8.dp)).background(VerdeColors.Background)
        .border(1.dp, VerdeColors.Border, RoundedCornerShape(8.dp)).testTag(CODE_BLOCK_TAG)) {
        Row(Modifier.fillMaxWidth().background(VerdeColors.PanelAlt).padding(start = 10.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(language ?: "code", Modifier.weight(1f), style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            NamedButton("Copy code", { clipboard.setText(AnnotatedString(code.removeSuffix("\n"))) }, padding = PaddingValues(horizontal = 12.dp))
        }
        val scroll = rememberScrollState()
        Text(text, Modifier.fillMaxWidth().horizontalEdgeFade(scroll, VerdeColors.Background).horizontalScroll(scroll)
            .padding(start = 10.dp, end = 10.dp, top = 8.dp, bottom = 10.dp),
            style = MaterialTheme.typography.bodySmall.copy(fontFamily = VerdeMono), softWrap = false)
    }
}

private fun List<MdBlock>.withFind(find: FindHighlight?): List<MdBlock> =
    if (find == null) this else searchBlocks(this, FindHighlighter(find))

private fun searchBlocks(blocks: List<MdBlock>, highlight: FindHighlighter): List<MdBlock> = blocks.map { block ->
    when (block) {
        is MdBlock.Paragraph -> block.copy(text = highlight.apply(block.text))
        is MdBlock.Heading -> block.copy(text = highlight.apply(block.text))
        is MdBlock.Bullets -> block.copy(items = block.items.map { searchBlocks(it, highlight) })
        is MdBlock.Quote -> block.copy(blocks = searchBlocks(block.blocks, highlight))
        is MdBlock.Table -> block.copy(rows = block.rows.map { it.map(highlight::apply) })
        is MdBlock.Code -> block.copy(search = highlight.apply(AnnotatedString(block.code)).spanStyles)
        MdBlock.Rule -> block
    }
}

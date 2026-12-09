package dev.verdeai.core

import kotlinx.serialization.decodeFromString
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Plain-JUnit JNI check against the real native core (`zig build jvm-lib`) for stateless
 * `vc_render_query` / `Native.renderQuery` streaming Markdown stability. Plain JUnit on purpose:
 * Robolectric sandboxes would load the native library in a second class loader.
 */
class StreamRevealJniTest {
    @Test fun jniRenderQuerySupportsStreamingMarkdownOffCoreThread() {
        val req = """{"utility":"markdown","text":"Hello **world","streaming":true}"""
        val bytes = JniCoreBridge.renderQuery(req)
        val parsed = CoreJson.decodeFromString<MarkdownQuery>(bytes.decodeToString())
        assertEquals(null, parsed.error)
        val nodes = parsed.data?.nodes.orEmpty()
        assertTrue("Expected non-empty AST nodes", nodes.isNotEmpty())
        fun hasKind(list: List<MarkdownNode>, kind: String): Boolean =
            list.any { it.kind == kind || hasKind(it.children, kind) }
        assertTrue("Unclosed bold must optimistically style as strong while streaming", hasKind(nodes, "strong"))

        val partialLinkReq = """{"utility":"markdown","text":"See [docs](https://ex","streaming":true}"""
        val partialBytes = JniCoreBridge.renderQuery(partialLinkReq)
        val partialParsed = CoreJson.decodeFromString<MarkdownQuery>(partialBytes.decodeToString())
        val renderedText = partialParsed.data?.nodes.orEmpty()
            .flatMap { it.children }
            .flatMap { it.children }
            .mapNotNull { it.text }
            .joinToString("")
        assertEquals("See ", renderedText)
    }
}

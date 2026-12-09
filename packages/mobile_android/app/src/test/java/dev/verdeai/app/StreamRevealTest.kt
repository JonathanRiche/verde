package dev.verdeai.app

import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import dev.verdeai.core.MarkdownNode
import dev.verdeai.core.RenderSpan
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class StreamRevealTest {
    @get:Rule val compose = createComposeRule()

    @Test fun revealCurveEasesBurstsAndSnapsPastMaxBacklog() {
        // First visible frame starts immediately when total > 0.
        val first = streamRevealStep(revealed = 0, total = 80, dtMs = 16f)
        assertTrue("First frame must reveal immediately, got $first", first in 2..10)

        // Subsequent 16ms frames ease smoothly rather than jumping the full 80-char burst.
        var cur = first
        var frames = 0
        val steps = mutableListOf<Int>()
        while (cur < 80 && frames < 120) {
            val next = streamRevealStep(cur, 80, 16f)
            assertTrue("Monotonic progress required", next > cur)
            steps.add(next - cur)
            cur = next
            frames++
        }
        assertEquals(80, cur)
        assertTrue("80-char burst should unfold across multiple frames, got $frames", frames >= 8)
        assertTrue("Per-frame step should stay small/smooth, max=${steps.max()}", steps.max() <= 16)

        // Backlog beyond STREAM_REVEAL_MAX_BACKLOG snaps immediately so reconnect catch-up never lags.
        assertEquals(5000, streamRevealStep(revealed = 100, total = 5000, dtMs = 16f))
    }

    @Test fun utf16BoundaryNeverSplitsSurrogatePairs() {
        val text = "Hi 🚀 world"
        // "Hi " is 3 chars; 🚀 is UTF-16 indices 3 and 4 (high + low surrogate).
        assertEquals(5, utf16SafeBoundary(text, 4))
        assertEquals("Hi 🚀", text.substring(0, utf16SafeBoundary(text, 4)))
        assertEquals(3, utf16SafeBoundary(text, 3))
        assertEquals(text.length, utf16SafeBoundary(text, text.length + 10))
    }

    @Test fun splitStreamingMarkdownKeepsFencesIntactAndSplitsCompletedParagraphs() {
        assertEquals("" to "Single paragraph", splitStreamingMarkdown("Single paragraph"))

        val twoParas = "First paragraph.\n\nSecond paragraph streaming"
        assertEquals("First paragraph." to "Second paragraph streaming", splitStreamingMarkdown(twoParas))

        // Blank lines INSIDE an open fenced code block must never split the fence.
        val openFence = "Intro\n\n```kotlin\nval a = 1\n\nval b = 2"
        assertEquals("Intro" to "```kotlin\nval a = 1\n\nval b = 2", splitStreamingMarkdown(openFence))

        // Once the fence closes and another paragraph starts, the fence moves into stablePrefix!
        val closedFence = "Intro\n\n```kotlin\nval a = 1\n\nval b = 2\n```\n\nClosing summary"
        assertEquals("Intro\n\n```kotlin\nval a = 1\n\nval b = 2\n```" to "Closing summary", splitStreamingMarkdown(closedFence))
    }

    @Test fun streamingMarkdownCachesSettledPrefixAndParsesOnlyActiveTail() {
        val stableCalls = mutableListOf<String>()
        val streamingCalls = mutableListOf<String>()
        val cache = mutableMapOf<String, RenderResult<List<MarkdownNode>>>()
        val source = object : MarkdownSource {
            private fun ast(t: String) = RenderResult(listOf(
                MarkdownNode("paragraph", 0uL, t.length.toULong(), children = listOf(
                    MarkdownNode("text", 0uL, t.length.toULong(), text = t),
                )),
            ))
            override fun cachedMarkdown(text: String): RenderResult<List<MarkdownNode>>? = cache[text]
            override suspend fun markdown(text: String): RenderResult<List<MarkdownNode>> {
                stableCalls.add(text)
                return ast(text).also { cache[text] = it }
            }
            override suspend fun markdownStreaming(text: String): RenderResult<List<MarkdownNode>> {
                streamingCalls.add(text)
                return ast(text)
            }
            override fun cachedHighlight(code: String, language: String): RenderResult<List<RenderSpan>>? = null
            override suspend fun highlight(code: String, language: String): RenderResult<List<RenderSpan>> = RenderResult(emptyList())
        }

        val body = mutableStateOf("Settled first paragraph.\n\nStreaming start")
        val streaming = mutableStateOf(true)
        compose.setContent {
            VerdeTheme {
                MarkdownText(body.value, source, {}, streaming = streaming.value)
            }
        }
        compose.waitForIdle()
        compose.onNodeWithText("Settled first paragraph.").assertIsDisplayed()
        compose.onNodeWithText("Streaming start").assertIsDisplayed()

        // Append more streaming tokens to the second paragraph: settled prefix must NOT re-parse!
        compose.runOnIdle { body.value = "Settled first paragraph.\n\nStreaming start and more words" }
        compose.waitForIdle()
        compose.onNodeWithText("Settled first paragraph.").assertIsDisplayed()
        compose.onNodeWithText("Streaming start and more words").assertIsDisplayed()
        assertEquals(listOf("Settled first paragraph."), stableCalls)
        assertTrue("Streaming tail must use markdownStreaming", streamingCalls.isNotEmpty())
        assertTrue("Ephemeral streaming tails must not pollute stable LRU cache", !cache.containsKey("Streaming start and more words"))

        // Commit turn: full exact text renders and caches.
        compose.runOnIdle { streaming.value = false }
        compose.waitForIdle()
        assertTrue(cache.containsKey(body.value))
    }
}

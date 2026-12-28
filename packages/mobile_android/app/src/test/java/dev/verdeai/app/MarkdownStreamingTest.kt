package dev.verdeai.app

import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import dev.verdeai.core.MarkdownNode
import dev.verdeai.core.RenderSpan
import kotlinx.coroutines.CompletableDeferred
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class MarkdownStreamingTest {
    @get:Rule val compose = createComposeRule()

    @Test fun streamingFinishesInFlightParseThenRendersLatestBody() {
        val release = CompletableDeferred<Unit>()
        val requested = mutableListOf<String>()
        val completed = mutableListOf<String>()
        val text = mutableStateOf("first")
        val source = object : MarkdownSource {
            override fun cachedMarkdown(text: String): RenderResult<List<MarkdownNode>>? = null
            override suspend fun markdown(text: String): RenderResult<List<MarkdownNode>> {
                requested.add(text)
                if (text == "first") release.await()
                completed.add(text)
                return RenderResult(listOf(MarkdownNode("paragraph", 0uL, text.length.toULong(), children =
                    listOf(MarkdownNode("text", 0uL, text.length.toULong(), text = text)))))
            }
            override fun cachedHighlight(code: String, language: String): RenderResult<List<RenderSpan>>? = null
            override suspend fun highlight(code: String, language: String): RenderResult<List<RenderSpan>> = error("Unexpected code block")
        }
        compose.setContent { VerdeTheme { MarkdownText(text.value, source, {}) } }
        compose.waitForIdle()
        compose.runOnIdle { assertEquals(listOf("first"), requested); text.value = "intermediate" }
        compose.waitForIdle()
        compose.runOnIdle { text.value = "latest complete response" }
        compose.waitForIdle()
        compose.runOnIdle { assertEquals(listOf("first"), requested); release.complete(Unit) }
        compose.waitForIdle()
        compose.runOnIdle {
            assertEquals(listOf("first", "latest complete response"), requested)
            assertEquals(requested, completed)
        }
        compose.onNodeWithText("latest complete response").assertIsDisplayed()
    }

    @Test fun streamingParagraphSplitKeepsPreviousParagraphVisibleWhileStableParses() {
        val releaseStable = CompletableDeferred<Unit>()
        val text = mutableStateOf("First paragraph")
        fun node(body: String) = RenderResult(
            listOf(
                MarkdownNode(
                    "paragraph",
                    0uL,
                    body.length.toULong(),
                    children = listOf(MarkdownNode("text", 0uL, body.length.toULong(), text = body.trim())),
                ),
            ),
        )
        val source = object : MarkdownSource {
            override fun cachedMarkdown(text: String): RenderResult<List<MarkdownNode>>? = null
            override suspend fun markdown(text: String): RenderResult<List<MarkdownNode>> {
                if (text == "First paragraph") releaseStable.await()
                return node(text)
            }
            override suspend fun markdownStreaming(text: String): RenderResult<List<MarkdownNode>> = node(text)
            override fun cachedHighlight(code: String, language: String): RenderResult<List<RenderSpan>>? = null
            override suspend fun highlight(code: String, language: String): RenderResult<List<RenderSpan>> = error("Unexpected code block")
        }
        compose.setContent { VerdeTheme { MarkdownText(text.value, source, {}, streaming = true) } }
        compose.waitForIdle()
        compose.onNodeWithText("First paragraph").assertIsDisplayed()

        // Split into a second paragraph while the stable prefix parse is still in flight:
        // the settled first paragraph must stay visible instead of being replaced by only the tail.
        compose.runOnIdle { text.value = "First paragraph\n\nSecond paragraph" }
        compose.waitForIdle()
        compose.onNodeWithText("First paragraph").assertIsDisplayed()

        compose.runOnIdle { releaseStable.complete(Unit) }
        compose.waitForIdle()
        compose.onNodeWithText("First paragraph").assertIsDisplayed()
        compose.onNodeWithText("Second paragraph").assertIsDisplayed()
    }

    @Test fun growingTailShowsItsLatestFinishedRender() {
        val releaseSecond = CompletableDeferred<Unit>()
        val never = CompletableDeferred<Unit>()
        val text = mutableStateOf("First")
        val rendered = mutableListOf<String>()
        val source = object : MarkdownSource {
            override fun cachedMarkdown(text: String): RenderResult<List<MarkdownNode>>? = null
            override suspend fun markdown(text: String): RenderResult<List<MarkdownNode>> = error("Unexpected settled render")
            override suspend fun markdownStreaming(text: String): RenderResult<List<MarkdownNode>> {
                rendered += text
                if (rendered.size == 2) releaseSecond.await()
                if (rendered.size == 3) never.await()
                val end = text.length.toULong()
                return RenderResult(listOf(MarkdownNode("paragraph", 0uL, end, children = listOf(MarkdownNode("text", 0uL, end, text = text)))))
            }
            override fun cachedHighlight(code: String, language: String): RenderResult<List<RenderSpan>>? = null
            override suspend fun highlight(code: String, language: String): RenderResult<List<RenderSpan>> = error("Unexpected code block")
        }
        compose.setContent { VerdeTheme { MarkdownText(text.value, source, {}, streaming = true) } }
        compose.waitForIdle()
        compose.runOnIdle { text.value = "FirstSecond" }
        compose.waitForIdle()
        compose.runOnIdle { text.value = "FirstSecondThird" }
        compose.waitForIdle()
        compose.runOnIdle { releaseSecond.complete(Unit) }
        compose.waitForIdle()
        assertEquals(3, rendered.size)
        compose.onNodeWithText(rendered[1]).assertIsDisplayed()
    }
}

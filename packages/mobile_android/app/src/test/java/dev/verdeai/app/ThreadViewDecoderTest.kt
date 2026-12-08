package dev.verdeai.app

import dev.verdeai.core.*
import kotlinx.serialization.json.*
import org.junit.Assert.*
import org.junit.Test

class ThreadViewDecoderTest {
    private fun view(rows: List<JsonElement>): JsonObject {
        val fixture = javaClass.classLoader!!.getResource("fixtures/d06/thread-streaming.json")!!.readText()
        val envelope = CoreJson.parseToJsonElement(fixture).jsonObject
        return JsonObject(envelope + ("data" to JsonObject(envelope["data"]!!.jsonObject + ("rows" to JsonArray(rows)))))
    }
    private fun row(id: String, text: String) = CoreJson.encodeToJsonElement(ChatRow(id, "assistant", body = text))

    @Test fun savedRowsReuseTheirDecodedStorageWhileMarkdownStreams() {
        val saved = row("saved", "history ".repeat(100_000))
        val decoder = ThreadViewDecoder()
        var text = ""
        var previous: ChatRow? = null
        for (piece in listOf("# Heading\n\n", "**Bold** and `code` ", "[link](https://example.test).\n\n", "- One\n- Two\n\n", "```zig\nconst n = 42;\n```\n", "Final 🌱")) {
            text += piece
            val envelope = view(listOf(saved, row("live", text)))
            val decoded = decoder.decode(envelope)!!
            assertEquals(CoreJson.decodeFromJsonElement<ThreadQuery>(envelope).data, decoded)
            if (previous != null) assertSame(previous, decoded.rows[0])
            previous = decoded.rows[0]
            assertEquals(text, decoded.rows[1].body)
        }
    }

    @Test fun loadedTranscriptDecodeCadenceBenchmark() {
        val saved = List(1000) { row("saved-$it", "History prose. ".repeat(100)) } +
            listOf(CoreJson.encodeToJsonElement(ChatRow("tool", "system", kind = "tool", body = "x".repeat(2_600_000),
                tool = ChatTool("call", "execute", "completed", output = "x".repeat(2_600_000)))))
        val pages = List(40) { view(saved + row("live", "**word** ".repeat(it + 1))) }
        // Warm up both paths; report host timings, never assert a device-independent time budget.
        val decoder = ThreadViewDecoder()
        repeat(3) { CoreJson.decodeFromJsonElement<ThreadQuery>(pages[0]); decoder.decode(pages[0]) }
        val before = pages.map { page ->
            val started = System.nanoTime()
            assertNotNull(CoreJson.decodeFromJsonElement<ThreadQuery>(page).data)
            (System.nanoTime() - started) / 1_000_000.0
        }.sorted()
        val after = pages.map { page ->
            val started = System.nanoTime()
            assertNotNull(decoder.decode(page))
            (System.nanoTime() - started) / 1_000_000.0
        }.sorted()
        println("stream-decode host rows=${saved.size} before_ms p50=${before[20]} p95=${before[38]} after_ms p50=${after[20]} p95=${after[38]}")
        assertEquals(CoreJson.decodeFromJsonElement<ThreadQuery>(pages.last()).data, decoder.decode(pages.last()))
    }

    @Test fun replacedReorderedAndRemovedRowsNeverReuseOldContent() {
        val a = row("a", "before")
        val b = row("b", "second")
        val decoder = ThreadViewDecoder()
        val first = decoder.decode(view(listOf(a, b)))!!
        val changed = decoder.decode(view(listOf(row("a", "after"), b)))!!
        assertEquals("after", changed.rows[0].body)
        assertNotSame(first.rows[0], changed.rows[0])
        assertSame(first.rows[1], changed.rows[1])
        assertEquals(listOf("second", "before"), decoder.decode(view(listOf(b, a)))!!.rows.map { it.body })
        assertNull(decoder.decode(null))
        val restored = decoder.decode(view(listOf(a, b)))!!
        assertNotSame(first.rows[0], restored.rows[0])
        assertEquals(listOf("before", "second"), restored.rows.map { it.body })
    }
}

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

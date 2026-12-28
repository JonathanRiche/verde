package dev.verdeai.app

import dev.verdeai.core.ExplorerFileView
import dev.verdeai.core.ExplorerReadResult
import dev.verdeai.core.FileKind
import org.junit.Assert.*
import org.junit.Test

/** Pure JVM tests for file viewer classification, error mapping, range streams, and text decoding. */
class FileViewerLogicTest {
    private fun sha256(text: String) =
        java.security.MessageDigest.getInstance("SHA-256").digest(text.encodeToByteArray()).joinToString("") { "%02x".format(it) }

    private fun editableView(path: String, text: String, canEdit: Boolean = true, truncated: Boolean = false) =
        ExplorerFileView("ws", "home", path, result = ExplorerReadResult("home", path, size = text.encodeToByteArray().size.toULong(),
            kind = if (path.endsWith(".md")) "markdown" else "text", encoding = "utf8", content = text, truncated = truncated,
            sha256 = if (truncated) null else sha256(text)), can_edit = canEdit && !truncated)

    @Test fun readOutcomeMarksOnlyCompleteEditableText() {
        val text = "# Title\n"
        val editable = readOutcome(editableView("a.md", text)) as EditableBytes
        assertEquals(sha256(text), editable.base.sha256)
        assertFalse(editable.base.bom)
        assertEquals(text, editable.bytes.decodeToString())
        assertTrue(readOutcome(editableView("a.txt", "\uFEFFhi")).let { it is EditableBytes && it.base.bom })
        assertTrue(readOutcome(editableView("a.txt", "x", canEdit = false)) is ByteArray)
        assertTrue(readOutcome(editableView("a.txt", "x", truncated = true)) is PartialBytes)
        // Images come through the native `file_open` path and are never editable.
        assertNull(readOutcome(editableView("a.png", "x")))
    }

    @Test fun fileErrorsKeepTimeoutAndServerFailuresDistinctFromNetwork() {
        val mapping = mapOf("offline" to FileProblem.Offline, "connecting" to FileProblem.Connecting, "timeout" to FileProblem.Timeout,
            "cancelled" to FileProblem.Interrupted, "busy" to FileProblem.Busy,
            "server_unavailable" to FileProblem.ServerUnavailable, "forbidden" to FileProblem.Forbidden,
            "host_file_too_large" to FileProblem.GatewayTooLarge, "too_large" to FileProblem.TooLarge,
            "unsupported" to FileProblem.Unsupported)
        for ((code, problem) in mapping) {
            assertEquals(problem, fileProblem(code))
            if (code != "offline") assertNotEquals("Can't reach the host", problemText(problem, MAX_DOCUMENT_BYTES).first)
        }
        for ((code, problem) in mapping.filterKeys { it !in setOf("too_large", "unsupported") }) {
            assertEquals(problem, (readFailure(code, true) as FileViewState).problem)
        }
        assertEquals(ViewerKind.Audio, viewerKind("a.M4A"))
        assertEquals(ViewerKind.Html, viewerKind("a.HTML"))
        assertEquals(FileKind.audio, viewerFetchKind("a.mp3"))
        assertTrue(isolatedHtml("<script>1</script>").contains("default-src 'none'"))
        assertTrue(isolatedHtml("<script>1</script>").contains("<script>1</script>"))
    }

    @Test fun previewRangesDoNotSkipTheReturnedSliceTwice() {
        for (start in listOf(7L, 35_000_000L, 5_000_000_000L)) {
            WebViewRangeStream("xyz".byteInputStream(), start).use { stream ->
                assertEquals(0, stream.available())
                assertEquals(start, stream.skip(start))
                assertEquals("xyz", stream.readBytes().decodeToString())
            }
        }
        // Also works when a future WebView consumes a partial body directly.
        WebViewRangeStream("xyz".byteInputStream(), 7).use { assertEquals("xyz", it.readBytes().decodeToString()) }
    }

    @Test fun pathsKindsAndLinesAreParsedConservatively() {
        assertEquals(ViewerKind.Markdown, viewerKind("/a/README.MD"))
        assertEquals(ViewerKind.Image, viewerKind("/a/b.JPeG"))
        assertEquals(ViewerKind.Pdf, viewerKind("/a/b.pdf"))
        assertEquals(ViewerKind.Office, viewerKind("/a/b.docx"))
        assertEquals(ViewerKind.Text, viewerKind("/a/Makefile"))
        assertEquals(ViewerKind.Text, viewerKind("/a/.env"))
        assertEquals(ViewerKind.Svg, viewerKind("/a/b.SVG"))
        assertEquals(FileKind.download, viewerFetchKind("/a/b.svg"))
        assertEquals(FileKind.html, viewerFetchKind("/a/index.htm"))
        assertEquals(FileKind.preview, viewerFetchKind("/a/b.docx"))
        assertEquals(FileKind.file, viewerFetchKind("/a/b.ts"))
        // The core owns the language map; the app sends every extension, lowercased.
        assertEquals("zig", diffLanguage("/w/src/provider_usage.zig"))
        assertEquals("py", diffLanguage("/w/Tool.PY"))
        assertEquals("ts", diffLanguage("web/src/greet.ts"))
        assertNull(diffLanguage("/w/Makefile"))
        assertNull(diffLanguage("/w/.gitignore"))
        assertNull(diffLanguage("/w/dir.d/notes."))
        assertEquals(MAX_TEXT_BYTES, viewerLimit(ViewerKind.Markdown))
        assertEquals(MAX_DOCUMENT_BYTES, viewerLimit(ViewerKind.Office))

        assertEquals("/w/src/a.ts", resolveFilePath("src/a.ts", "/w/"))
        assertEquals("/w/src/a.ts", resolveFilePath("./src/a.ts", "/w"))
        assertEquals("/abs/a.ts", resolveFilePath("/abs/a.ts", null))
        assertNull(resolveFilePath("src/a.ts", null))
        assertNull(resolveFilePath("src/a.ts", "relative-root"))
        assertNull(resolveFilePath("  ", "/w"))

        assertEquals(LineTarget(10, 20), LineTarget.of(10, 20))
        assertEquals(LineTarget(10, null), LineTarget.of(10, 5))
        assertNull(LineTarget.of(0, null))
        assertNull(LineTarget.of(null, 4))
        assertTrue(12 in LineTarget(10, 20) && 21 !in LineTarget(10, 20) && 10 in LineTarget(10))

        val text = "a\r\nbb\n\nlast"
        val starts = lineStarts(text)
        assertArrayEquals(intArrayOf(0, 3, 6, 7), starts)
        assertEquals(listOf("a", "bb", "", "last"), starts.indices.map { text.substring(starts[it], lineEnd(text, starts, it)) })
        assertArrayEquals(intArrayOf(0), lineStarts(""))
        assertEquals("x", decodeText(byteArrayOf(0xEF.toByte(), 0xBB.toByte(), 0xBF.toByte(), 'x'.code.toByte())))
        assertNull(decodeText(byteArrayOf('a'.code.toByte(), 0)))
        assertNull(decodeText(byteArrayOf(0xFF.toByte(), 0xFE.toByte())))
    }

    @Test fun markdownChunksKeepsOversizedLineAfterFenceSplit() {
        val longLine = "x".repeat(40) + "\n"
        val doc = "```txt\n" + "a".repeat(20) + "\n" + longLine + "tail\n```\n"
        val chunks = markdownChunks(doc, maxBytes = 42)
        assertTrue(chunks.size >= 2)
        assertTrue("Expected oversized line to be preserved across fence split", chunks.any { it.contains(longLine.trimEnd()) })
        assertTrue("Expected no empty code block chunk", chunks.none { it == "```txt\n```" })
    }
}

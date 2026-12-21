package dev.verdeai.app

import dev.verdeai.core.*
import org.junit.Assert.*
import org.junit.Test

/** The same preview rules as iOS (MediaPreviewsTests.swift). */
class MediaPreviewsTest {
    private fun node(kind: String, path: String? = null, children: List<MarkdownNode> = emptyList(), text: String? = null) =
        MarkdownNode(kind, 0uL, 0uL, text = text, children = children, citation = path?.let { FileCitation(it) })

    @Test fun onlyPlayableAndDecodableTypesPreview() {
        listOf("a.png", "a.JPG", "a.jpeg", "a.webp", "a.gif", "a.bmp").forEach { assertEquals(it, MediaKind.Image, mediaKind(it)) }
        listOf("a.mp4", "a.M4V", "a.mov").forEach { assertEquals(it, MediaKind.Video, mediaKind(it)) }
        listOf("a.svg", "a.pdf", "a.webm", "mp4", ".mp4", "a.kt").forEach { assertNull(it, mediaKind(it)) }
        assertEquals(ViewerKind.Video, viewerKind("/w/clip.MP4"))
        assertEquals(FileKind.audio, viewerFetchKind("/w/clip.mp4"))
    }

    @Test fun linksInOrderOnceAndNeverFromFences() {
        val nodes = listOf(
            node("paragraph", children = listOf(node("code", "/w/b.png"), node("link", "/w/a.mp4"), node("code", "/w/notes.md"))),
            node("list", children = listOf(node("item", children = listOf(node("paragraph", children = listOf(node("code", "/w/b.png"), node("code", "c.jpg"))))))),
            node("code_block", text = "/w/fenced.png"),
        )
        assertEquals(listOf("/w/b.png", "/w/a.mp4", "c.jpg"), mediaCitations(nodes).map { it.path })
        assertEquals(MAX_PREVIEWS_PER_MESSAGE, mediaCitations(List(30) { node("code", "/w/$it.png") }).size)
    }

    @Test fun limitsShrinkOnMeteredData() {
        assertEquals(16L * 1024 * 1024, imagePreviewLimit(false)); assertEquals(4L * 1024 * 1024, imagePreviewLimit(true))
        assertEquals(4L * 1024 * 1024, posterBudget(false)); assertEquals(1L * 1024 * 1024, posterBudget(true))
    }

    @Test fun durationsAndWidths() {
        assertEquals("0:05", videoDuration(5_900)); assertEquals("12:03", videoDuration(723_000)); assertEquals("1:02:03", videoDuration(3_723_000))
        assertEquals(240f, previewWidth(16f / 9), 0f); assertEquals(96f, previewWidth(.4f), 0f); assertEquals(160f, previewWidth(1f), 0f)
    }

    @Test fun posterReadsStopAtTheirBudget() {
        var fetched = 0L
        val source = RangeAudioSource(10L * 1024 * 1024) { _, count -> fetched += count; ByteArray(count) }
        source.budget = 1024L * 1024
        val buffer = ByteArray(1024)
        for (i in 0 until 4) assertEquals(1024, source.readAt(i * 1024L * 1024, buffer, 0, 1024))
        assertThrows(java.io.IOException::class.java) { source.readAt(9L * 1024 * 1024, buffer, 0, 1024) }
        assertEquals(1024L * 1024, fetched)
    }

    @Test fun aSharedPathPreviewsTheMessagesOwnDevice() {
        fun device(id: String, phase: String) = DeviceProjection(id, id, workspaces = null)
        assertNull(mediaTarget(FileCitation("/w/a.png"), MediaOrigin(null, "ws"), listOf(device("a", "ready"))))
        // Relative links need the workspace's root.
        assertNull(mediaTarget(FileCitation("a.png"), MediaOrigin("a", "ws"), listOf(device("a", "ready"))))
        val target = mediaTarget(FileCitation("/w/a.png"), MediaOrigin("a", "ws"), listOf(device("a", "ready")))
        assertEquals(MediaTarget("a", "ws", "/w/a.png", online = false), target)
    }
}

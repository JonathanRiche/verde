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

    @Test fun attachedVideosAreReadByIdFromSentUserMessagesOnly() {
        val id = "0123456789abcdef0123456789abcdef"
        fun file(name: String, mime: String, reference: String? = "verde-attachment:$id") =
            ChatAttachment(local_id = "l", name = name, mime = mime, byte_size = "9", reference = reference)
        val row = ChatRow(id = "m", role = "user", body = "", message_id = "m")
        fun path(a: ChatAttachment, r: ChatRow = row) = attachedVideoPath(r, a, "ws", "chat")
        assertEquals("verde-attachment:ws/chat/$id/My trip.mp4", path(file("My trip.mp4", "video/mp4")))
        assertEquals("verde-attachment:ws/chat/$id/Attached file.mov", path(file("verde-attachment:$id", "video/quicktime")))
        assertEquals("verde-attachment:ws/chat/$id/a.MOV", path(file("a.MOV", "application/octet-stream")))
        // The stored original stays a chip: other types, unsent messages, and references that aren't ids.
        assertNull(path(file("a.pdf", "application/pdf"))); assertNull(path(file("a.bin", "application/octet-stream")))
        assertNull(path(file("a.webm", "video/webm"))); assertNull(path(file("a.mp4", "video/mp4", null)))
        assertNull(path(file("a.mp4", "video/mp4", "/home/u/a.mp4"))); assertNull(path(file("a.mp4", "video/mp4", "verde-attachment:../../etc/passwd")))
        assertNull(path(file("a.mp4", "video/mp4"), row.copy(message_id = null))); assertNull(path(file("a.mp4", "video/mp4"), row.copy(role = "assistant")))
        // It opens in the player as it is, never against a workspace folder.
        val opened = path(file("My trip.mp4", "video/mp4"))!!
        assertEquals(opened, resolveFilePath(opened, "/w")); assertEquals(ViewerKind.Video, viewerKind(opened)); assertEquals("My trip.mp4", basename(opened))
    }

    @Test fun onlyACallKeepsTheAudioFromAVideo() {
        assertTrue(callOwnsAudio(android.media.AudioManager.MODE_IN_COMMUNICATION)); assertTrue(callOwnsAudio(android.media.AudioManager.MODE_IN_CALL))
        assertFalse(callOwnsAudio(android.media.AudioManager.MODE_NORMAL)); assertFalse(callOwnsAudio(android.media.AudioManager.MODE_RINGTONE))
    }
}

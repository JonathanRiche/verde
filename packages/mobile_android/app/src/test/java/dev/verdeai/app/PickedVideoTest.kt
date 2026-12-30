package dev.verdeai.app

import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.IOException
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

class PickedVideoTest {
    @Test fun keepsVideoMimeAndRecognizesGenericPickerTypes() {
        assertEquals("video/mp4", ImageAttachments.videoMime("VIDEO/MP4", "123"))
        assertEquals("video/quicktime", ImageAttachments.videoMime("application/octet-stream", "My Trip.MOV"))
        assertEquals("video/x-m4v", ImageAttachments.videoMime(null, "clip.m4v"))
        assertNull(ImageAttachments.videoMime("image/jpeg", "photo.mov"))
    }

    @Test fun streamsOriginalBytesInOrderFromShortProviderReads() = runBlocking {
        val chunkSize = AttachmentSupport.STAGE_CHUNK_BYTES
        val original = ByteArray(chunkSize + 3) { (it % 251).toByte() }
        var closed = false
        val video = PickedVideo("My Trip.mov", "video/quicktime", null) {
            object : ByteArrayInputStream(original) {
                override fun read(b: ByteArray, off: Int, len: Int) = super.read(b, off, minOf(len, 127))
                override fun close() { closed = true }
            }
        }
        val received = ByteArrayOutputStream()
        val sizes = mutableListOf<Int>()
        assertEquals(original.size, readDraftVideo(video) { offset, bytes ->
            assertEquals(received.size(), offset)
            sizes += bytes.size
            received.write(bytes)
        })
        assertEquals(listOf(chunkSize, 3), sizes)
        assertArrayEquals(original, received.toByteArray())
        assertTrue(closed)
    }

    @Test fun rejectsOversizedAndTruncatedVideoStreams() = runBlocking {
        val source = byteArrayOf(1, 2, 3)
        val oversized = PickedVideo("clip.mp4", "video/mp4", null) { source.inputStream() }
        val truncated = PickedVideo("clip.mp4", "video/mp4", 4) { source.inputStream() }
        assertTrue(runCatching { readDraftVideo(oversized, limit = 2) { _, _ -> fail("Oversized chunk staged") } }
            .exceptionOrNull() is AttachmentTooLarge)
        val error = runCatching { readDraftVideo(truncated) { _, _ -> } }.exceptionOrNull()
        assertTrue(error is IOException)
        assertFalse(error is AttachmentTooLarge)
    }
}

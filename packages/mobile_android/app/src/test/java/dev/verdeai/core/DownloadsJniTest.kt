package dev.verdeai.core

import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.mapNotNull
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import okhttp3.OkHttpClient
import okhttp3.mockwebserver.Dispatcher
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest
import okhttp3.mockwebserver.SocketPolicy
import okhttp3.tls.HandshakeCertificates
import okhttp3.tls.HeldCertificate
import okio.Buffer
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import java.io.File
import java.nio.file.Files
import java.util.Base64
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicInteger

/**
 * Resumable downloads end to end on the JVM: the real native core decides, the real [EffectExecutor]
 * moves the bytes, and a pinned HTTPS server misbehaves. Plain JUnit, like the other JNI tests.
 */
class DownloadsJniTest {
    private class MemoryStore : SecureStore {
        val values = HashMap<String, String>()
        override suspend fun get(key: String): String? = synchronized(values) { values[key] }
        override suspend fun put(key: String, value: String) { synchronized(values) { values[key] = value } }
        override suspend fun delete(key: String) { synchronized(values) { values.remove(key) } }
    }

    private val cert = HeldCertificate.Builder().addSubjectAlternativeName("localhost").build()
    private val server = MockWebServer()
    private val trust = HandshakeCertificates.Builder().addTrustedCertificate(cert.certificate).build()
    private val client = OkHttpClient.Builder().sslSocketFactory(trust.sslSocketFactory(), trust.trustManager).build()
    private val dir: File = Files.createTempDirectory("verde-downloads").toFile()
    private val files = DownloadFiles(dir)
    private val hosts = CopyOnWriteArrayList<CoreHost>()
    private val tokens = AtomicInteger()
    private val requests = CopyOnWriteArrayList<RecordedRequest>()
    @Volatile private var content = bytes(1)
    @Volatile private var tag = "\"v1\""
    /** The answers to the first requests for the file; after those it is served as it should be. */
    private val script = java.util.concurrent.ConcurrentLinkedQueue<(RecordedRequest) -> MockResponse>()

    @Before fun setUp() {
        server.useHttps(HandshakeCertificates.Builder().heldCertificate(cert).build().sslSocketFactory(), false)
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse = when (request.requestUrl?.encodedPath) {
                "/.well-known/verde-runtime" -> json("""{"access_protocol_version":1,"runtime_id":"${"1".repeat(32)}","instance_id":"${"2".repeat(32)}","https_url":"$origin","wss_url":"${origin.replace("https", "wss")}/ws","capabilities":["access.pair.v1"]}""")
                "/auth/access-token" -> json("""{"access_protocol_version":1,"access_token":"${"%064x".format(tokens.incrementAndGet())}","token_type":"Bearer","expires_at_ms":${System.currentTimeMillis() + 900_000},"scopes":["repository:read"]}""")
                "/api/file" -> { requests += request; script.poll()?.invoke(request) ?: serve(request) }
                else -> MockResponse().setResponseCode(503)
            }
        }
        server.start()
    }

    @After fun tearDown() {
        runBlocking { hosts.forEach { it.close() } }
        server.shutdown()
        client.dispatcher.executorService.shutdown()
        client.connectionPool.evictAll()
        dir.deleteRecursively()
    }

    private fun json(body: String) = MockResponse().setHeader("Content-Type", "application/json").setBody(body)
    private fun bytes(seed: Int, size: Int = 3_000_000) = ByteArray(size).also { java.util.Random(seed.toLong()).nextBytes(it) }

    /** What the gateway does: one range when If-Range names this version, else the whole file. */
    private fun serve(request: RecordedRequest): MockResponse {
        val from = request.getHeader("Range")?.removePrefix("bytes=")?.removeSuffix("-")?.toInt()?.takeIf { request.getHeader("If-Range") == tag }
        val response = MockResponse().setHeader("ETag", tag).setBody(Buffer().write(content, from ?: 0, content.size - (from ?: 0)))
        if (from != null) response.setResponseCode(206).setHeader("Content-Range", "bytes $from-${content.size - 1}/${content.size}")
        return response
    }
    private fun dropped(request: RecordedRequest) = serve(request).setSocketPolicy(SocketPolicy.DISCONNECT_DURING_RESPONSE_BODY)

    private val origin by lazy { server.url("/").toString().removeSuffix("/") }

    private suspend fun host(downloads: DownloadFiles = files): CoreHost {
        val pin = java.security.MessageDigest.getInstance("SHA-256").digest(cert.certificate.publicKey.encoded).joinToString("") { "%02x".format(it) }
        val runtime = "1".repeat(32)
        fun encode(json: String) = Base64.getEncoder().encodeToString(json.toByteArray())
        val store = MemoryStore()
        store.values["vc/1/phone/profile"] = encode("""{"version":1,"origin":"$origin","wss_url":"${origin.replace("https", "wss")}/ws","spki_sha256":"$pin","runtime_id":"$runtime","instance_id":"${"2".repeat(32)}"}""")
        store.values["vc/1/phone/credential"] = encode("""{"version":1,"runtime_id":"$runtime","device_id":"${"3".repeat(32)}","device_credential":"${"4".repeat(64)}","scopes":["repository:read"]}""")
        val host = CoreHost.create(Config(1, "phone", "Phone", null, null, 1, "", 0uL), EffectExecutor(store, "phone", baseClient = client, downloads = downloads, clock = { System.nanoTime() / 1_000_000 }))
        hosts += host
        host.send { n, w -> EventStart(now_ms = n, wall_time_ms = w, foreground = true, network_available = true) }
        return host
    }
    private suspend fun CoreHost.start(id: String, resume: DownloadResume? = null) = send { n, w -> EventDownloadStart(now_ms = n, wall_time_ms = w,
        intent_id = "start-$id", download_id = id, path = "/w/app.apk", transport = DownloadTransport.app, resume = resume) }
    private suspend fun CoreHost.await(id: String, vararg states: DownloadState): Download = withTimeout(30_000) {
        downloads.mapNotNull { view -> view?.items?.firstOrNull { it.download_id == id } }.first { it.state in states }
    }
    private suspend fun CoreHost.finished(id: String, files: DownloadFiles = this@DownloadsJniTest.files) {
        val end = await(id, DownloadState.finished, DownloadState.failed)
        assertEquals(end.error?.message, DownloadState.finished, end.state)
        assertArrayEquals(content, files.file(id).readBytes())
    }

    @Test fun aConnectionDroppedMidBodyContinuesFromTheSavedBytes() = runBlocking<Unit> {
        script += ::dropped
        script += ::dropped
        val host = host()
        host.start("d1")
        host.finished("d1")
        assertEquals(3, requests.size)
        assertNull(requests[0].getHeader("Range"))
        val offsets = requests.drop(1).map { it.getHeader("Range")!!.removePrefix("bytes=").removeSuffix("-").toLong() }
        assertTrue("$offsets", offsets[0] > 0 && offsets[1] > offsets[0])
        assertTrue(requests.all { it.getHeader("Accept-Encoding") == "identity" })
        host.send { n, w -> EventDownloadDismiss(now_ms = n, wall_time_ms = w, intent_id = "done", download_id = "d1") }
        assertFalse(files.file("d1").exists())
    }

    @Test fun aFileChangedBetweenAttemptsIsDownloadedWholeAgain() = runBlocking<Unit> {
        script += { request -> dropped(request).also { content = bytes(2); tag = "\"v2\"" } }
        val host = host()
        host.start("d1")
        host.finished("d1")
        assertNotNull(requests[1].getHeader("Range"))
        assertEquals("\"v1\"", requests[1].getHeader("If-Range"))
    }

    @Test fun aWholeAnswerToARangeAndAWrongRangeNeverMixVersions() = runBlocking<Unit> {
        script += ::dropped
        // Claims the asked range, but of another version: refused, then started over.
        script += { request -> serve(request).setHeader("ETag", "\"other\"") }
        script += ::dropped
        script += { request -> MockResponse().setHeader("ETag", tag).setBody(Buffer().write(content)).also { assertNotNull(request.getHeader("Range")) } }
        val host = host()
        host.start("d1")
        host.finished("d1")
        assertNull(requests[2].getHeader("Range"))
        assertEquals(4, requests.size)
    }

    @Test fun anExpiredTokenIsReplacedAndTheDownloadContinues() = runBlocking<Unit> {
        script += ::dropped
        script += { MockResponse().setResponseCode(401).setBody("{}") }
        val host = host()
        host.start("d1")
        host.finished("d1")
        assertNotEquals(requests[1].getHeader("Authorization"), requests[2].getHeader("Authorization"))
        assertEquals(requests[1].getHeader("Range"), requests[2].getHeader("Range"))
        assertNotNull(requests[2].getHeader("Range"))
    }

    @Test fun aNewProcessContinuesFromWhatAKilledOneLeft() = runBlocking<Unit> {
        script += { request -> serve(request).throttleBody(300_000, 200, java.util.concurrent.TimeUnit.MILLISECONDS) }
        val first = host()
        first.start("d1")
        withTimeout(20_000) { first.downloads.first { (it?.items?.firstOrNull()?.received ?: 0) > 500_000 } }
        // What a kill leaves: the disk as it is at some moment while bytes arrive. Nobody closes anything.
        val left = Files.createTempDirectory("verde-killed").toFile()
        try {
            dir.listFiles()!!.forEach { it.copyTo(File(left, it.name)) }
            assertEquals(DownloadState.downloading, first.downloads.value!!.items.single().state)
            val killed = DownloadFiles(left)
            val saved = killed.resume("d1")!!
            assertTrue(saved.received in 500_001 until content.size)
            assertEquals(content.size.toLong(), saved.total)
            assertEquals(tag, saved.validator)
            first.finished("d1")
            val second = host(killed)
            second.start("d1", saved)
            second.finished("d1", killed)
            assertEquals("bytes=${saved.received}-", requests.last().getHeader("Range"))
            assertEquals(2, requests.size)
        } finally { left.deleteRecursively() }
    }

    @Test fun cancelDeletesTheBytes() = runBlocking<Unit> {
        val second = host()
        script += { request -> serve(request).throttleBody(300_000, 200, java.util.concurrent.TimeUnit.MILLISECONDS) }
        second.start("d2")
        second.await("d2", DownloadState.downloading)
        withTimeout(20_000) { while (files.file("d2").length() == 0L) delay(20) }
        second.send { n, w -> EventDownloadCancel(now_ms = n, wall_time_ms = w, intent_id = "cancel", download_id = "d2") }
        second.await("d2", DownloadState.cancelled)
        delay(500)
        assertFalse(files.file("d2").exists())
    }

    @Test fun aMissingFileFailsAtOnceAndLeavesNothing() = runBlocking<Unit> {
        script += ::dropped
        script += { MockResponse().setResponseCode(404).setBody("{}") }
        val host = host()
        host.start("d1")
        val end = host.await("d1", DownloadState.failed)
        assertEquals("not_found", end.error?.code)
        assertFalse(end.can_resume)
        assertEquals(2, requests.size)
        assertFalse(files.file("d1").exists())
    }

    /** The core's 30 s of silence are too long for a test, so this one talks to the executor itself. */
    @Test fun onlySilenceEndsAnAttemptNeverItsLength() = runBlocking<Unit> {
        val events = java.util.concurrent.LinkedBlockingQueue<Event>()
        val executor = EffectExecutor(MemoryStore(), "phone", baseClient = client, downloads = files, clock = { System.nanoTime() / 1_000_000 })
        executor.attach { completion -> events.add(completion(System.nanoTime() / 1_000_000, System.currentTimeMillis())) }
        val origin = server.url("/").toString().removeSuffix("/")
        val pin = java.security.MessageDigest.getInstance("SHA-256").digest(cert.certificate.publicKey.encoded).joinToString("") { "%02x".format(it) }
        fun fetch(id: String) = executor.execute(EffectDownloadFetch(effect_id = id, generation = "1", download_id = id, transport = DownloadTransport.app, attach = false,
            url = "$origin/api/file?download=1&path=/w/app.apk", headers = emptyList(), offset = 0, end = null, total = null, validator = null, idle_timeout_ms = 2_000, tls = Tls(origin, pin)))
        fun done(id: String): EventDownloadDone {
            while (true) when (val event = events.poll(20, java.util.concurrent.TimeUnit.SECONDS) ?: throw AssertionError("no event")) {
                is EventDownloadResponse -> executor.execute(EffectDownloadWrite(effect_id = "w$id", generation = "1", request_id = id, download_id = id, offset = 0,
                    truncate = true, total = content.size.toLong(), validator = tag, progress_interval_ms = 250))
                is EventDownloadDone -> return event
                else -> Unit
            }
        }
        try {
            // Slow but steady: longer than the limit as a whole, every pause far shorter.
            script += { request -> serve(request).throttleBody(200_000, 200, java.util.concurrent.TimeUnit.MILLISECONDS) }
            val start = System.nanoTime()
            fetch("slow")
            assertNull(done("slow").error)
            assertTrue((System.nanoTime() - start) / 1_000_000 > 2_000)
            assertArrayEquals(content, files.file("slow").readBytes())
            // A third of the body, then nothing for twice the limit. If silence didn't end it, the rest would follow and it would finish.
            script += { request -> serve(request).throttleBody(1_000_000, 4, java.util.concurrent.TimeUnit.SECONDS) }
            fetch("stall")
            val stalled = done("stall")
            assertEquals(TransportFailureKind.timeout, stalled.error?.kind)
            assertEquals(files.file("stall").length(), stalled.position)
            assertTrue(stalled.position in 1L until content.size)
        } finally { executor.close() }
    }
}

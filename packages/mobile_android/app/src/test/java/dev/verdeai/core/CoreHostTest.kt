package dev.verdeai.core

import kotlinx.coroutines.*
import kotlinx.coroutines.channels.Channel
import kotlinx.serialization.encodeToString
import kotlinx.serialization.decodeFromString
import okhttp3.*
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.tls.HandshakeCertificates
import okhttp3.tls.HeldCertificate
import org.junit.Assert.*
import org.junit.Test
import java.util.Base64
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong
import javax.crypto.KeyGenerator

class CoreHostTest {
    private class MemoryStore : SecureStore {
        val values = mutableMapOf<String,String>()
        var fail = false
        override suspend fun get(key: String): String? { if (fail) throw java.io.IOException("fixture"); return values[key] }
        override suspend fun put(key: String, value: String) { if (fail) throw java.io.IOException("fixture"); values[key] = value }
        override suspend fun delete(key: String) { values.remove(key) }
    }
    private class FakeCore : CoreBridge {
        val events = Channel<Event>(Channel.UNLIMITED)
        var effects: List<Effect> = emptyList()
        var reaction: (Event) -> List<Effect> = { emptyList() }
        var thread = 0L
        var freed = false
        var queryStatus: Int? = null
        var authState: String? = null
        var answer: (String) -> String? = { null }
        val selectors = mutableListOf<String>()
        private fun checkThread() {
            val current = Thread.currentThread().id
            if (thread == 0L) thread = current
            check(thread == current)
        }
        override fun create(config: ByteArray): Long { checkThread(); return 1 }
        override fun handle(host: Long, event: ByteArray): ByteArray {
            checkThread(); check(!freed)
            val decoded = CoreJson.decodeFromString<Event>(event.decodeToString())
            events.trySend(decoded)
            val batch = effects + reaction(decoded)
            effects = emptyList()
            return CoreJson.encodeToString(EffectBatch(1, "1", batch)).encodeToByteArray()
        }
        override fun query(host: Long, selector: String): ByteArray {
            checkThread(); check(!freed); selectors.add(selector)
            queryStatus?.let { throw CoreFailure(it) }
            if (selector == "hosts" && authState != null) return CoreJson.encodeToString(
                HostsQuery(1,"2",HostsView(listOf(HostView("test","Test",null,null,null,"disabled",Lifecycle.foreground,authState!!,"empty",emptyList(),emptyList(),null,null,false,null)),emptyList()),null)).encodeToByteArray()
            return (answer(selector) ?: """{"api_version":1,"revision":"2","data":null,"error":null}""").encodeToByteArray()
        }
        override fun free(host: Long) { checkThread(); check(!freed); freed = true }
        suspend inline fun <reified T : Event> next(): T = withTimeout(5_000) {
            while (true) { val event = events.receive(); if (event is T) return@withTimeout event }
            error("unreachable")
        }
    }
    private val config = Config(1, "test", "Test", null, null, 1, "01234567890123456789012345678901", 1uL)
    private fun executor(store: SecureStore = MemoryStore(), client: OkHttpClient = OkHttpClient()): EffectExecutor {
        val clock = AtomicLong(10)
        return EffectExecutor(store, "test", { clock.incrementAndGet() }, { 1000 }, baseClient=client)
    }
    private suspend fun start(host: CoreHost) = host.send { n,w -> EventStart(now_ms=n, wall_time_ms=w, foreground=true, network_available=true) }

    @Test fun inputStatusFromQueryAfterBatchRemainsFatal() = runBlocking {
        val core = FakeCore()
        core.queryStatus = 1
        core.effects = listOf(EffectStateChanged("view", "1", "1", listOf("hosts")))
        val traces = java.util.concurrent.CopyOnWriteArrayList<String>()
        val host = CoreHost.create(config, executor(), core, traceMetadata=traces::add)
        try {
            try { start(host); fail("Expected batch failure") }
            catch (_: CoreFailure) { }
            assertTrue(host.failed.value)
            assertTrue(core.freed)
            assertEquals(listOf("core_failure kind=native status=1"), traces.filter { it.startsWith("core_failure") })
        } finally { host.close() }
    }

    @Test fun storageTimersViewsAndShutdown() = runBlocking {
        val core = FakeCore()
        val store = MemoryStore()
        val key = "vc/1/test/credential"
        core.effects = listOf(EffectSecureStorePut("put", "1", key, "YWJj"),
            EffectSecureStoreGet("get", "1", key), EffectSetTimer("timer", "1", "t", 200, "retry"),
            EffectSetTimer("cancel", "1", "cancelled", 10_000, "retry"), EffectCancelTimer("c", "1", "cancelled"),
            EffectStateChanged("view", "1", "2", listOf("hosts", "operations", "home", "workspaces")))
        val host = CoreHost.create(config, executor(store), core)
        try {
            start(host)
            assertNull(core.next<EventSecureStoreDone>().error)
            assertEquals("YWJj", core.next<EventSecureStoreValue>().value_base64)
            assertEquals("t", core.next<EventTimerFired>().timer_id)
            assertEquals("2", host.hosts.value?.revision)
            assertEquals("2", host.operations.value?.revision)
            assertEquals(4, host.views.value.size)
            core.effects = listOf(EffectSecureStoreDelete("del", "1", key), EffectSecureStoreGet("missing", "1", key))
            host.send { n,w -> EventForeground(now_ms=n, wall_time_ms=w) }
            assertNull(core.next<EventSecureStoreDone>().error)
            assertNull(core.next<EventSecureStoreValue>().value_base64)
            store.fail = true
            core.effects = listOf(EffectSecureStoreGet("fail", "1", key))
            host.send { n,w -> EventForeground(now_ms=n, wall_time_ms=w) }
            assertEquals(PlatformFailureCode.io, core.next<EventSecureStoreValue>().error?.code)
        } finally { host.close() }
        assertTrue(core.freed)
    }

    @Test fun anUnchangedListIsNotPublishedAgain() = runBlocking {
        val core = FakeCore()
        var revision = 1
        var loading = false
        core.answer = { selector -> if (selector != "home") null else
            """{"api_version":1,"revision":"$revision","data":{"items":[],"loading":$loading,"stale":false,"incomplete_scopes":[],"error":null},"error":null}""" }
        val host = CoreHost.create(config, executor(), core)
        suspend fun announce() {
            core.effects = listOf(EffectStateChanged("view", "1", "$revision", listOf("home")))
            host.send { n, w -> EventForeground(now_ms = n, wall_time_ms = w) }
        }
        try {
            announce()
            val first = host.home.value!!
            val shown = host.shared.value
            revision = 2; announce()
            assertSame(first, host.home.value)
            assertSame(shown, host.shared.value)
            revision = 3; loading = true; announce()
            assertEquals("3", host.home.value?.revision)
        } finally { host.close() }
    }

    @Test fun coreWipeRetiresCachedThreadAndComposerViews() = runBlocking {
        val core = FakeCore()
        val host = CoreHost.create(config, executor(), core)
        try {
            core.effects=listOf(EffectStateChanged("view","1","1",listOf("hosts","thread:fixture","composer:fixture")))
            start(host)
            assertTrue(host.views.value.containsKey("thread:fixture"))
            core.authState="signing_out"
            core.effects=listOf(EffectStateChanged("wipe","1","2",listOf("hosts")))
            host.send { n,w -> EventForgetHost(now_ms=n,wall_time_ms=w,intent_id="forget",host_id="test") }
            assertEquals(setOf("hosts"),host.views.value.keys)
            assertNull(host.home.value)
            assertNull(host.workspaces.value)
        } finally { host.close() }
    }

    @Test fun coreWipeIgnoresTrailingScopesInSameBatch() = runBlocking {
        val core = FakeCore()
        val host = CoreHost.create(config, executor(), core)
        try {
            core.effects = listOf(EffectStateChanged("view", "1", "1", listOf("hosts", "thread:fixture", "manage", "peer_intro")))
            start(host)
            assertTrue(host.views.value.containsKey("manage"))
            assertTrue(host.views.value.containsKey("peer_intro"))
            core.selectors.clear()
            core.authState = "signing_out"
            core.effects = listOf(
                EffectStateChanged(
                    "wipe",
                    "1",
                    "2",
                    listOf("hosts", "operations", "thread:fixture", "home", "workspaces", "attention", "manage", "companion", "schedules", "peer_intro"),
                ),
            )
            host.send { n, w -> EventForgetHost(now_ms = n, wall_time_ms = w, intent_id = "forget", host_id = "test") }
            // The companion and the schedules answer empty, which is what clears their screens.
            assertEquals(setOf("hosts", "operations", "companion", "schedules"), host.views.value.keys)
            assertEquals(listOf("hosts", "operations", "companion", "schedules"), core.selectors)
            assertNull(host.home.value)
            assertNull(host.workspaces.value)
            assertNull(host.attention.value)
            assertNull(host.downloads.value)
        } finally { host.close() }
    }

    private class TlsFixture : AutoCloseable {
        val cert = HeldCertificate.Builder().addSubjectAlternativeName("localhost").build()
        val server = MockWebServer()
        val client = OkHttpClient.Builder().sslSocketFactory(
            HandshakeCertificates.Builder().addTrustedCertificate(cert.certificate).build().let { it.sslSocketFactory() },
            HandshakeCertificates.Builder().addTrustedCertificate(cert.certificate).build().trustManager,
        ).build()
        init {
            val serverTls = HandshakeCertificates.Builder().heldCertificate(cert).build()
            server.useHttps(serverTls.sslSocketFactory(), false)
            server.start()
        }
        val pin get() = java.security.MessageDigest.getInstance("SHA-256").digest(cert.certificate.publicKey.encoded)
            .joinToString("") { "%02x".format(it) }
        val origin get() = server.url("/").toString().removeSuffix("/")
        fun http(id: String = "http", pin: String = this.pin, cap: Long = 1000) = EffectHttpRequest(id,"1","POST",server.url("/api/rpc").toString(),emptyList(),"e30=",3000,cap,Tls(origin,pin))
        override fun close() { server.shutdown(); client.dispatcher.executorService.shutdown(); client.connectionPool.evictAll() }
    }

    @Test fun rpcTimingContainsOnlyAllowlistedMetadata() = runBlocking<Unit> {
        TlsFixture().use { fixture ->
            val core = FakeCore()
            val traces = java.util.concurrent.CopyOnWriteArrayList<String>()
            val host = CoreHost.create(config, executor(client=fixture.client), core, traceMetadata=traces::add)
            try {
                for (method in listOf("chat.message.list", "private-method")) {
                    fixture.server.enqueue(MockResponse().setBody("private-response"))
                    val body = """{"method":"$method","params":{"token":"private-token","text":"private-content"}}"""
                    core.effects = listOf(fixture.http("private-effect-id").copy(
                        body_base64=Base64.getEncoder().encodeToString(body.encodeToByteArray())))
                    start(host)
                    assertEquals(200, core.next<EventHttpResponse>().status)
                }
                val timings = traces.filter { it.startsWith("rpc_kind=") }
                assertEquals(2, timings.size)
                assertTrue(timings[0].startsWith("rpc_kind=chat.message.list elapsed_ms="))
                assertTrue(timings[1].startsWith("rpc_kind=other elapsed_ms="))
                assertTrue(traces.none { "private-" in it })
            } finally { host.close() }
        }
    }

    @Test fun fileFetchKeepsTheBodyInMemoryAndReportsOnlyTheStatus() = runBlocking<Unit> {
        TlsFixture().use { fixture ->
            val core = FakeCore()
            val host = CoreHost.create(config, executor(client=fixture.client), core)
            fun fetch(id: String, cap: Long = 1000) = EffectFileFetch(id, "1", "intent-$id",
                fixture.server.url("/api/file?path=/w/a.md").toString(), listOf(Header("Authorization", "Bearer t")), 3000, cap,
                Tls(fixture.origin, fixture.pin))
            try {
                fixture.server.enqueue(MockResponse().setHeader("Content-Type", "text/markdown").setBody("# secret notes"))
                core.effects = listOf(fetch("ok"))
                start(host)
                val response = core.next<EventHttpResponse>()
                assertEquals(200, response.status)
                assertNull(response.body_base64)
                assertTrue(response.headers.isEmpty())
                val request = fixture.server.takeRequest(2, TimeUnit.SECONDS)!!
                assertEquals("GET", request.method)
                assertEquals("Bearer t", request.getHeader("Authorization"))
                val body = host.takeFile("intent-ok")!!
                assertEquals("# secret notes", body.bytes.decodeToString())
                assertEquals("text/markdown", body.contentType)
                fixture.server.enqueue(MockResponse().setResponseCode(206).setHeader("Content-Type", "audio/mpeg")
                    .setHeader("Content-Range", "bytes 7-9/10").setBody("xyz"))
                body.previewAccess!!.open("/w/story/audio.mp3", "GET", "bytes=7-9").use { asset ->
                    assertEquals(206, asset.code)
                    assertEquals("bytes 7-9/10", asset.header("Content-Range"))
                    body.previewAccess!!.stream(asset).use { assertEquals("xyz", it.readBytes().decodeToString()) }
                }
                val assetRequest = fixture.server.takeRequest(2, TimeUnit.SECONDS)!!
                assertEquals("/w/story/audio.mp3", assetRequest.requestUrl!!.queryParameter("path"))
                assertEquals("1", assetRequest.requestUrl!!.queryParameter("download"))
                assertEquals("bytes=7-9", assetRequest.getHeader("Range"))
                assertEquals("Bearer t", assetRequest.getHeader("Authorization"))
                body.close()

                assertNull(host.takeFile("intent-ok"))

                // Repeated downloads consume bodies independently while reusing the pinned socket.
                repeat(3) { index ->
                    val bytes=ByteArray(2 * 1024 * 1024) { (it + index).toByte() }
                    fixture.server.enqueue(MockResponse().setHeader("Content-Type", "image/jpeg")
                        .setBody(okio.Buffer().write(bytes)))
                    core.effects=listOf(fetch("image-$index", cap=bytes.size.toLong()))
                    host.send { n,w -> EventForeground(now_ms=n, wall_time_ms=w) }
                    val completed=core.next<EventHttpResponse>()
                    assertNull(completed.error)
                    assertEquals(200, completed.status)
                    assertNull(completed.body_base64)
                    assertArrayEquals(bytes, host.takeFile("intent-image-$index")!!.bytes)
                    assertNull(host.takeFile("intent-image-$index"))
                    val repeated=fixture.server.takeRequest(2, TimeUnit.SECONDS)!!
                    assertEquals("Bearer t", repeated.getHeader("Authorization"))
                    assertEquals(index + 2, repeated.sequenceNumber)
                }

                fixture.server.enqueue(MockResponse().setResponseCode(403).setBody("{\"error\":\"path_outside_workspace\"}"))
                core.effects = listOf(fetch("denied"))
                host.send { n,w -> EventForeground(now_ms=n, wall_time_ms=w) }
                assertEquals(403, core.next<EventHttpResponse>().status)
                assertNull(host.takeFile("intent-denied"))
                fixture.server.takeRequest(2, TimeUnit.SECONDS)

                fixture.server.enqueue(MockResponse().setBody("way too large"))
                core.effects = listOf(fetch("cap", cap = 4))
                host.send { n,w -> EventForeground(now_ms=n, wall_time_ms=w) }
                assertEquals(TransportFailureCode.resource, core.next<EventHttpResponse>().error?.code)
                assertNull(host.takeFile("intent-cap"))
                fixture.server.takeRequest(2, TimeUnit.SECONDS)
            } finally { host.close() }
        }
    }

    @Test fun streamedDownloadsAndAudioRangesStayOffTheHeap() = runBlocking<Unit> {
        TlsFixture().use { fixture ->
            val core = FakeCore()
            val host = CoreHost.create(config, executor(client=fixture.client), core)
            fun effect(id: String, ranges: Boolean = false) = EffectFileFetch(id, "1", id,
                fixture.server.url("/api/file?download=1&path=/w/audio.mp3").toString(),
                if (ranges) listOf(Header("Range", "bytes=0-0")) else emptyList(), 3000, 0, Tls(fixture.origin, fixture.pin))
            try {
                val payload = okio.Buffer()
                val chunk = ByteArray(64 * 1024) { 42 }
                repeat(528) { payload.write(chunk) }
                fixture.server.enqueue(MockResponse().setBody(payload))
                core.effects = listOf(effect("disk")); start(host)
                assertEquals(200, core.next<EventHttpResponse>().status)
                fixture.server.takeRequest(2, TimeUnit.SECONDS)
                val disk = host.takeFile("disk")!!
                val file = disk.file!!
                assertEquals(528L * chunk.size, disk.size)
                disk.openStream().use { assertEquals(42, it.read()) }
                disk.close(); assertFalse(file.exists())

                fixture.server.enqueue(MockResponse().setResponseCode(206).setHeader("Accept-Ranges", "bytes")
                    .setHeader("Content-Range", "bytes 0-0/1000").setBody("a"))
                core.effects = listOf(effect("ranges", true)); start(host)
                assertEquals(206, core.next<EventHttpResponse>().status)
                assertEquals("bytes=0-0", fixture.server.takeRequest(2, TimeUnit.SECONDS)!!.getHeader("Range"))
                val audio = host.takeFile("ranges")!!
                fixture.server.enqueue(MockResponse().setResponseCode(206).setHeader("Content-Range", "bytes 500-999/1000")
                    .setBody("b".repeat(500)))
                val bytes = ByteArray(12)
                assertEquals(12, audio.audioSource!!.readAt(500, bytes, 0, bytes.size))
                assertEquals("b".repeat(12), bytes.decodeToString())
                assertEquals("bytes=500-999", fixture.server.takeRequest(2, TimeUnit.SECONDS)!!.getHeader("Range"))
                audio.close()
            } finally { host.close() }
        }
    }

    @Test fun httpSuccessPinMismatchAndSystemTrust() = runBlocking {
        TlsFixture().use { fixture ->
            val core = FakeCore()
            val host = CoreHost.create(config, executor(client=fixture.client), core)
            try {
                fixture.server.enqueue(MockResponse().setBody("reply"))
                core.effects = listOf(fixture.http())
                start(host)
                val response = core.next<EventHttpResponse>()
                assertNull(response.error?.code?.name, response.error)
                assertEquals(200, response.status)
                assertEquals("reply", String(Base64.getDecoder().decode(response.body_base64)))
                assertEquals(0, fixture.server.takeRequest(2, TimeUnit.SECONDS)!!.sequenceNumber)
                fixture.server.enqueue(MockResponse().setBody("reused"))
                core.effects = listOf(fixture.http("warm"))
                host.send { n,w -> EventForeground(now_ms=n, wall_time_ms=w) }
                assertNull(core.next<EventHttpResponse>().error)
                // A second request with the same trust decision uses the established TLS socket.
                assertEquals(1, fixture.server.takeRequest(2, TimeUnit.SECONDS)!!.sequenceNumber)
                core.effects = listOf(fixture.http("bad", "0".repeat(64)))
                host.send { n,w -> EventForeground(now_ms=n, wall_time_ms=w) }
                assertEquals(TransportFailureCode.pin_mismatch, core.next<EventHttpResponse>().error?.code)
                assertNull(fixture.server.takeRequest(200, TimeUnit.MILLISECONDS))
                fixture.server.enqueue(MockResponse().setBody("too large"))
                core.effects = listOf(fixture.http("cap", cap=2))
                host.send { n,w -> EventForeground(now_ms=n, wall_time_ms=w) }
                assertEquals(TransportFailureCode.resource, core.next<EventHttpResponse>().error?.code)
                // Returning to the original pin still gets a new connection after trust changed.
                assertEquals(0, fixture.server.takeRequest(2, TimeUnit.SECONDS)!!.sequenceNumber)
            } finally { host.close() }
            val untrustedCore = FakeCore()
            val untrustedHost = CoreHost.create(config, executor(), untrustedCore)
            try {
                untrustedCore.effects = listOf(fixture.http())
                start(untrustedHost)
                assertEquals(TransportFailureKind.tls, untrustedCore.next<EventHttpResponse>().error?.kind)
                assertNull(fixture.server.takeRequest(200, TimeUnit.MILLISECONDS))
            } finally { untrustedHost.close() }
        }
    }

    @Test fun noRedirectOrRetryReplay() = runBlocking {
        TlsFixture().use { fixture ->
            val core = FakeCore()
            val host = CoreHost.create(config, executor(client=fixture.client), core)
            try {
                fixture.server.enqueue(MockResponse().setResponseCode(503).setHeader("Retry-After", "0"))
                core.effects = listOf(fixture.http("busy").copy(method="GET", body_base64=null))
                start(host)
                val busy = core.next<EventHttpResponse>()
                assertNull(busy.error?.code?.name, busy.error)
                assertEquals(503, busy.status)
                assertEquals("0", busy.headers.first { it.name.equals("Retry-After", true) }.value)
                fixture.server.takeRequest(2, TimeUnit.SECONDS)
                assertNull(fixture.server.takeRequest(100, TimeUnit.MILLISECONDS))
                fixture.server.enqueue(MockResponse().setResponseCode(302).setHeader("Location", fixture.server.url("/elsewhere")))
                core.effects = listOf(fixture.http("redirect"))
                host.send { n,w -> EventForeground(now_ms=n, wall_time_ms=w) }
                assertEquals(302, core.next<EventHttpResponse>().status)
                fixture.server.takeRequest(2, TimeUnit.SECONDS)
                assertNull(fixture.server.takeRequest(100, TimeUnit.MILLISECONDS))
            } finally { host.close() }
        }
    }

    @Test fun probeDistinguishesUnavailableNetworkFromUntrustedCertificate() = runBlocking {
        TlsFixture().use { fixture ->
            val closedPort = java.net.ServerSocket(0, 1, java.net.InetAddress.getLoopbackAddress()).use { it.localPort }
            val core = FakeCore()
            val host = CoreHost.create(config, executor(), core)
            try {
                core.effects = listOf(EffectTlsProbe("network-probe", "1", "https://127.0.0.1:$closedPort"))
                start(host)
                val unavailable = core.next<EventTlsPeer>()
                assertFalse(unavailable.system_trusted)
                assertEquals(TransportFailureKind.network, unavailable.error?.kind)
                assertTrue(unavailable.spki_sha256.isEmpty())
                core.effects = listOf(EffectTlsProbe("certificate-probe", "1", fixture.origin))
                host.send { n,w -> EventForeground(now_ms=n, wall_time_ms=w) }
                val rejected = core.next<EventTlsPeer>()
                assertFalse(rejected.system_trusted)
                assertEquals(TransportFailureKind.tls, rejected.error?.kind)
            } finally { host.close() }
        }
    }

    @Test fun websocketRoundTripAndProbe() = runBlocking {
        TlsFixture().use { fixture ->
            fixture.server.enqueue(MockResponse().setHeader("Sec-WebSocket-Protocol", "verde.v1").withWebSocketUpgrade(object : WebSocketListener() {
                override fun onMessage(socket: WebSocket, text: String) { socket.send(text); socket.close(1000, null) }
                override fun onClosing(socket: WebSocket, code: Int, reason: String) { socket.close(code, null) }
            }))
            val core = FakeCore()
            val host = CoreHost.create(config, executor(client=fixture.client), core)
            try {
                core.effects = listOf(EffectWsOpen("ws", "1", fixture.server.url("/ws").toString().replace("https:","wss:"), listOf("verde.v1", "verde.ticket.fixture"), Tls(fixture.origin,fixture.pin), 1000))
                core.reaction = { if (it is EventWsOpen) listOf(EffectWsSend("send", "1", "ws", "fixture")) else emptyList() }
                start(host)
                assertEquals("verde.v1", core.next<EventWsOpen>().protocol)
                assertEquals("fixture", core.next<EventWsMessage>().text)
                assertTrue(core.next<EventWsClosed>().clean)
                assertEquals("verde.v1, verde.ticket.fixture", fixture.server.takeRequest(2,TimeUnit.SECONDS)?.getHeader("Sec-WebSocket-Protocol"))
                core.effects = listOf(EffectTlsProbe("probe", "1", fixture.origin))
                host.send { n,w -> EventForeground(now_ms=n, wall_time_ms=w) }
                val peer = core.next<EventTlsPeer>()
                assertTrue(peer.system_trusted)
                assertEquals(fixture.pin, peer.spki_sha256)
                assertNull(fixture.server.takeRequest(200,TimeUnit.MILLISECONDS))
            } finally { host.close() }
        }
    }

    @Test fun websocketEmptyCloseFrameIsCleanInsteadOfTlsFailure() = runBlocking {
        TlsFixture().use { fixture ->
            // A legal empty close frame is surfaced by OkHttp as code 1005.
            // Send it as raw bytes because WebSocket.close rightly forbids
            // transmitting that sentinel as a status code.
            fixture.server.dispatcher = object : okhttp3.mockwebserver.Dispatcher() {
                override fun dispatch(request: okhttp3.mockwebserver.RecordedRequest): MockResponse {
                    val key = request.getHeader("Sec-WebSocket-Key")!!
                    val accept = Base64.getEncoder().encodeToString(java.security.MessageDigest.getInstance("SHA-1")
                        .digest((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").toByteArray()))
                    return MockResponse().setResponseCode(101)
                        .setHeader("Connection", "Upgrade").setHeader("Upgrade", "websocket")
                        .setHeader("Sec-WebSocket-Accept", accept).setHeader("Sec-WebSocket-Protocol", "verde.v1")
                        .setBody(okio.Buffer().write(byteArrayOf(0x88.toByte(), 0)))
                }
            }
            val core = FakeCore()
            val host = CoreHost.create(config, executor(client=fixture.client), core)
            try {
                core.effects = listOf(EffectWsOpen("ws", "1", fixture.server.url("/ws").toString().replace("https:", "wss:"),
                    listOf("verde.v1"), Tls(fixture.origin, fixture.pin), 1000))
                start(host)
                core.next<EventWsOpen>()
                val closed = core.next<EventWsClosed>()
                assertTrue(closed.clean)
                assertEquals(1005, closed.code)
                assertNull(closed.error)
            } finally { host.close() }
        }
    }

    @Test fun classifyTransportFailureSeparatesSocketDropsFromCertificateErrors() {
        val conscryptReset = javax.net.ssl.SSLException(
            "Read error: ssl=0x7f0000: I/O error during system call, Connection reset by peer"
        )
        assertEquals(
            TransportFailure(TransportFailureKind.network, TransportFailureCode.reset),
            EffectExecutor.classifyTransportFailure(conscryptReset),
        )
        assertEquals(
            TransportFailure(TransportFailureKind.network, TransportFailureCode.reset),
            EffectExecutor.classifyTransportFailure(javax.net.ssl.SSLHandshakeException("Connection closed by peer")),
        )
        assertEquals(
            TransportFailure(TransportFailureKind.network, TransportFailureCode.reset),
            EffectExecutor.classifyTransportFailure(
                javax.net.ssl.SSLHandshakeException("Handshake aborted").apply { initCause(java.io.EOFException()) }
            ),
        )
        assertEquals(
            TransportFailure(TransportFailureKind.network, TransportFailureCode.reset),
            EffectExecutor.classifyTransportFailure(
                javax.net.ssl.SSLException("Write error").apply {
                    initCause(java.net.SocketException("Software caused connection abort"))
                }
            ),
        )
        assertEquals(
            TransportFailure(TransportFailureKind.timeout, TransportFailureCode.timeout),
            EffectExecutor.classifyTransportFailure(
                javax.net.ssl.SSLException("Read timed out").apply { initCause(java.net.SocketTimeoutException("timeout")) }
            ),
        )

        // Genuine certificate / trust / pin / hostname errors remain TLS failures.
        assertEquals(
            TransportFailure(TransportFailureKind.tls, TransportFailureCode.certificate),
            EffectExecutor.classifyTransportFailure(
                javax.net.ssl.SSLHandshakeException("Trust anchor for certification path not found").apply {
                    initCause(java.security.cert.CertPathValidatorException("untrusted"))
                }
            ),
        )
        assertEquals(
            TransportFailure(TransportFailureKind.tls, TransportFailureCode.certificate),
            EffectExecutor.classifyTransportFailure(
                javax.net.ssl.SSLHandshakeException("Expired").apply {
                    initCause(java.security.cert.CertificateException("expired"))
                }
            ),
        )
        assertEquals(
            TransportFailure(TransportFailureKind.tls, TransportFailureCode.pin_mismatch),
            EffectExecutor.classifyTransportFailure(
                javax.net.ssl.SSLPeerUnverifiedException("Certificate pinning failure!\n  Peer certificate chain:")
            ),
        )
        assertEquals(
            TransportFailure(TransportFailureKind.tls, TransportFailureCode.hostname),
            EffectExecutor.classifyTransportFailure(javax.net.ssl.SSLPeerUnverifiedException("Hostname host.example not verified")),
        )
    }

    @Test fun probeEvictsWarmPooledSocketBeforeReconnect() = runBlocking {
        TlsFixture().use { fixture ->
            val core = FakeCore()
            val host = CoreHost.create(config, executor(client=fixture.client), core)
            try {
                fixture.server.enqueue(MockResponse().setBody("first"))
                core.effects = listOf(fixture.http("r1"))
                start(host)
                assertEquals(200, core.next<EventHttpResponse>().status)
                assertEquals(0, fixture.server.takeRequest(2, TimeUnit.SECONDS)!!.sequenceNumber)

                // Warm request reuses pooled TLS socket.
                fixture.server.enqueue(MockResponse().setBody("second"))
                core.effects = listOf(fixture.http("r2"))
                host.send { n,w -> EventForeground(now_ms=n, wall_time_ms=w) }
                assertEquals(200, core.next<EventHttpResponse>().status)
                assertEquals(1, fixture.server.takeRequest(2, TimeUnit.SECONDS)!!.sequenceNumber)

                // A fresh TLS probe evicts the idle pooled socket so subsequent HTTP uses a clean connection.
                core.effects = listOf(EffectTlsProbe("probe", "1", fixture.origin))
                host.send { n,w -> EventForeground(now_ms=n, wall_time_ms=w) }
                assertEquals(fixture.pin, core.next<EventTlsPeer>().spki_sha256)

                fixture.server.enqueue(MockResponse().setBody("fresh"))
                core.effects = listOf(fixture.http("r3"))
                host.send { n,w -> EventForeground(now_ms=n, wall_time_ms=w) }
                assertEquals(200, core.next<EventHttpResponse>().status)
                assertEquals(0, fixture.server.takeRequest(2, TimeUnit.SECONDS)!!.sequenceNumber)
            } finally { host.close() }
        }
    }

    @Test fun encryptedStoreRoundTripAndTampering() = runBlocking {
        val master = KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()
        val serializer = CredentialSerializer { master }
        val output = java.io.ByteArrayOutputStream()
        val value = mapOf("vc/1/test/credential" to "fixture-secret")
        serializer.writeTo(value, output)
        val encrypted = output.toByteArray()
        assertFalse(String(encrypted).contains("fixture-secret"))
        assertEquals(value, serializer.readFrom(encrypted.inputStream()))
        encrypted[encrypted.lastIndex] = (encrypted.last().toInt() xor 1).toByte()
        try { serializer.readFrom(encrypted.inputStream()); fail("tamper accepted") }
        catch (_: javax.crypto.AEADBadTagException) { }
    }

    @Test fun nonMonotonicClockIsClampedAndRejectedCompletionDoesNotKillHost() = runBlocking {
        val core = FakeCore()
        val rawClock = java.util.concurrent.atomic.AtomicLong(5_000)
        val exec = EffectExecutor(MemoryStore(), "test", { rawClock.get() }, { 1000 })
        val host = CoreHost.create(config, exec, core)
        try {
            start(host)
            val first = core.next<EventStart>()
            assertEquals(5_000L, first.now_ms)
            // Clock steps backward (e.g. Doze / clock jitter): CoreHost clamps monotonically.
            rawClock.set(4_200)
            host.send { n, w -> EventForeground(now_ms = n, wall_time_ms = w) }
            val second = core.next<EventForeground>()
            assertEquals(5_000L, second.now_ms)
            assertFalse(host.failed.value)

            // A rejected effect completion (CoreInputRejected) must NOT poison CoreHost into fatal.
            var rejectOnce = true
            core.reaction = { event ->
                if (event is EventTimerFired && rejectOnce) {
                    rejectOnce = false
                    throw CoreInputRejected(1)
                }
                emptyList()
            }
            core.effects = listOf(EffectSetTimer("t-reject", "1", "retry", 10, "retry"))
            host.send { n, w -> EventForeground(now_ms = n, wall_time_ms = w) }
            assertEquals("retry", core.next<EventTimerFired>().timer_id)
            // Host stays alive and handles subsequent events normally.
            rawClock.set(5_100)
            host.send { n, w -> EventForeground(now_ms = n, wall_time_ms = w) }
            assertEquals(5_100L, core.next<EventForeground>().now_ms)
            assertFalse(host.failed.value)
        } finally { host.close() }
    }
}

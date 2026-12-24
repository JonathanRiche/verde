package dev.verdeai.core

import android.os.SystemClock
import kotlinx.coroutines.*
import kotlinx.coroutines.channels.Channel
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import okhttp3.*
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.RequestBody.Companion.toRequestBody
import okio.ByteString
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.net.Socket
import java.net.InetSocketAddress
import java.net.SocketTimeoutException
import java.security.cert.X509Certificate
import java.util.Base64
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import javax.net.ssl.*

typealias Completion = (Long, Long) -> Event

/** Allowlisted transport metadata only: never include URLs, payloads, headers or exception text. */
enum class SocketTraceEvent { Starting, Open, Traffic, LocalClose, PeerClose, Failure, SendRejected, InvalidProtocol, Oversized, Binary, ExecutorClosed }
data class SocketTrace(val socket: Long, val event: SocketTraceEvent, val ageMs: Long,
    val messages: Long, val code: Int? = null, val failure: TransportFailureCode? = null)


enum class TerminalTimingStage { WriteHttp, TailHttp, InputHandle, InputDispatch, OutputApply }
data class TerminalTiming(val stage: TerminalTimingStage, val elapsedMs: Long)

/** Owns platform work for one host. Callbacks enqueue events; they never call JNI. */
class EffectExecutor(
    private val store: SecureStore,
    private val hostId: String,
    private val clock: () -> Long = { SystemClock.elapsedRealtime() },
    private val wallClock: () -> Long = { System.currentTimeMillis() },
    private val notify: (EffectNotify) -> Unit = {},
    // Tests may supply a loopback CA. Production always uses the platform trust manager.
    private val baseClient: OkHttpClient = OkHttpClient(),
    /** D-12: bodies of `file_fetch` effects, held in memory only until the viewer takes them. */
    val files: FileSink = FileSink(),
    /** Partial files of resumable downloads; without it every download fails as "can't save". */
    private val downloads: DownloadFiles? = null,
    private val socketTrace: (SocketTrace) -> Unit = {},
    private val terminalTiming: ((TerminalTiming) -> Unit)? = null,
) : AutoCloseable {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    // The core caps outstanding correlations at 256. OkHttp's default five per
    // origin would let parked tails queue interactive requests behind them.
    private val networkDispatcher = Dispatcher().apply {
        maxRequests = 256
        maxRequestsPerHost = 256
    }
    private val fileRequests = ConcurrentHashMap<String, String>()
    fun discardFile(intentId: String) { files.discard(intentId); fileRequests.remove(intentId)?.let { calls[it]?.cancel() } }

    private val calls = ConcurrentHashMap<String, Call>()
    private val sockets = ConcurrentHashMap<String, SocketState>()
    private val socketSequence = AtomicLong()
    private val timers = ConcurrentHashMap<String, Job>()
    private val clients = ConcurrentHashMap.newKeySet<OkHttpClient>()
    private var poolKey: Pair<String, String>? = null
    private var trustedPool: ConnectionPool? = null

    /** Reuse TLS only within the exact origin and pin authorized by the core. */
    @Synchronized private fun pool(url: HttpUrl, tls: Tls): ConnectionPool {
        check(!closed.get())
        val key = Pair("${url.scheme}://${url.host}:${url.port}", tls.spki_sha256)
        if (key != poolKey) {
            trustedPool?.evictAll()
            // Cap idle keep-alive to 60s (instead of OkHttp's 5-minute default) so stale
            // half-open NAT/Tailscale flows are not silently reused after minutes of idle time.
            trustedPool = ConnectionPool(5, 60, TimeUnit.SECONDS)
            poolKey = key
        }
        return trustedPool!!
    }

    private val storage = Channel<suspend () -> Unit>(Channel.UNLIMITED)
    @Volatile private var completion: ((Completion) -> Unit)? = null
    private val closed = AtomicBoolean(false)
    init { require(hostId.matches(Regex("[A-Za-z0-9_-]{1,128}"))); scope.launch { for (operation in storage) operation() } }
    internal fun attach(callback: (Completion) -> Unit) { check(completion == null); completion = callback }
    fun now() = clock()
    fun wall() = wallClock()
    private fun emit(event: Completion) { if (!closed.get()) completion?.invoke(event) }

    fun execute(effect: Effect) {
        check(!closed.get()) { "executor_closed" }
        when (effect) {
            is EffectHttpRequest -> http(effect)
            is EffectHttpCancel -> calls.remove(effect.request_id)?.cancel()
            is EffectFileFetch -> fileFetch(effect)
            is EffectWsOpen -> websocket(effect)
            is EffectWsSend -> sockets[effect.socket_id]?.let {
                if (!it.socket.send(effect.text)) it.finish(null, false, failure(TransportFailureKind.network, TransportFailureCode.reset), SocketTraceEvent.SendRejected)
            }
            is EffectWsClose -> sockets[effect.socket_id]?.let {
                it.socket.close(effect.code, null)
                // Local close must promptly release the socket even if the peer never replies.
                it.finish(effect.code, true, null, SocketTraceEvent.LocalClose)
            }
            is EffectSetTimer -> {
                timers.remove(effect.timer_id)?.cancel()
                lateinit var job: Job
                job = scope.launch(start = CoroutineStart.LAZY) {
                    delay(effect.delay_ms.coerceAtLeast(0))
                    timers.remove(effect.timer_id, job)
                    emit { n, w -> EventTimerFired(now_ms=n, wall_time_ms=w, timer_id=effect.timer_id, generation=effect.generation) }
                }
                timers[effect.timer_id] = job
                job.start()
            }
            is EffectCancelTimer -> timers.remove(effect.timer_id)?.cancel()
            is EffectSecureStoreGet -> storage.trySend {
                var value: String? = null
                val error = storageResult(effect.key) { value = store.get(effect.key) }
                emit { n, w -> EventSecureStoreValue(now_ms=n, wall_time_ms=w, effect_id=effect.effect_id, generation=effect.generation, key=effect.key, value_base64=value, error=error) }
            }.getOrThrow()
            is EffectSecureStorePut -> storage.trySend {
                val error = storageResult(effect.key) { store.put(effect.key, effect.value_base64) }
                storeDone(effect.effect_id, effect.generation, effect.key, error)
            }.getOrThrow()
            is EffectSecureStoreDelete -> storage.trySend {
                val error = storageResult(effect.key) { store.delete(effect.key) }
                storeDone(effect.effect_id, effect.generation, effect.key, error)
            }.getOrThrow()
            is EffectTlsProbe -> probe(effect)
            is EffectNotify -> notify(effect)
            is EffectLog -> Unit // No platform logging, including opaque core diagnostic fields.
            is EffectTerminalOutput -> emit { n, w -> EventTerminalApplied(now_ms=n, wall_time_ms=w,
                effect_id=effect.effect_id, generation=effect.generation, terminal_id=effect.terminal_id,
                grid_revision="0", error=PlatformFailure(PlatformFailureCode.unavailable)) }
            is EffectDownloadFetch -> download(effect)
            is EffectDownloadWrite -> attempts[effect.request_id]?.write(effect)
            is EffectDownloadStop -> attempts[effect.request_id]?.stop()
            is EffectDownloadDelete -> {
                attempts.values.filter { it.effect.download_id == effect.download_id }.forEach { it.delete() }
                downloads?.delete(effect.download_id)
            }
            is EffectStateChanged -> error("state_change_requires_host")
        }
    }

    private suspend fun storageResult(key: String, operation: suspend () -> Unit): PlatformFailure? = try {
        require(key.startsWith("vc/1/$hostId/") && key.length <= 4096) { "invalid_storage_scope" }
        operation(); null
    } catch (e: CancellationException) { throw e }
      catch (_: android.security.keystore.UserNotAuthenticatedException) { PlatformFailure(PlatformFailureCode.locked) }
      catch (_: SecurityException) { PlatformFailure(PlatformFailureCode.denied) }
      catch (_: Exception) { PlatformFailure(PlatformFailureCode.io) }

    private fun storeDone(id: String, generation: String, key: String, error: PlatformFailure?) = emit { n, w ->
        EventSecureStoreDone(now_ms=n, wall_time_ms=w, effect_id=id, generation=generation, key=key, error=error)
    }

    private fun secureUrl(value: String, tls: Tls): HttpUrl {
        val url = value.replaceFirst(Regex("^wss:"), "https:").toHttpUrl()
        val origin = tls.origin.toHttpUrl()
        require(url.isHttps && origin.isHttps && url.host == origin.host && url.port == origin.port &&
            url.username.isEmpty() && url.password.isEmpty() && url.fragment == null &&
            origin.username.isEmpty() && origin.password.isEmpty() && origin.encodedPath == "/" &&
            origin.query == null && origin.fragment == null) { "invalid_tls_origin" }
        return url
    }

    /** [download]: `timeout` limits silence only, on a connection of its own. */
    private fun client(url: HttpUrl, tls: Tls, timeout: Long, download: Boolean = false): OkHttpClient {
        require(tls.spki_sha256.matches(Regex("[0-9a-f]{64}"))) { "invalid_pin" }
        val digest = tls.spki_sha256.chunked(2).map { it.toInt(16).toByte() }.toByteArray()
        val okhttpPin = "sha256/" + Base64.getEncoder().encodeToString(digest)
        // Pinner is checked after system trust + hostname validation and before HTTP bytes.
        // A trust-scoped pool avoids a TCP/TLS handshake for every terminal key/poll.
        var originalHeaders: Headers? = null
        val sent = AtomicBoolean(false)
        return baseClient.newBuilder().dispatcher(networkDispatcher).connectionPool(if (download) ConnectionPool(0, 1, TimeUnit.MILLISECONDS) else pool(url, tls))
            .eventListener(object : EventListener() {
                override fun requestHeadersStart(call: Call) {
                    if (!sent.compareAndSet(false, true)) call.cancel()
                }
            })
            .addInterceptor { chain ->
                val response = chain.proceed(chain.request())
                originalHeaders?.let { response.newBuilder().headers(it).build() } ?: response
            }
            .addNetworkInterceptor { chain ->
                val response = chain.proceed(chain.request())
                // OkHttp retries 503 + Retry-After: 0 even with retries disabled.
                // Hide that hint from its follow-up layer, then restore original headers.
                if (response.code == 503) {
                    originalHeaders = response.headers
                    response.newBuilder().header("Retry-After", "2147483647").build()
                } else response
            }
            .followRedirects(false).followSslRedirects(false).retryOnConnectionFailure(false)
            .cookieJar(CookieJar.NO_COOKIES).cache(null).authenticator(Authenticator.NONE)
            .proxyAuthenticator(Authenticator.NONE)
            .certificatePinner(CertificatePinner.Builder().add(url.host, okhttpPin).build())
            // Bound connect/write timeouts at 5s so dead half-open sockets fail fast instead of
            // hanging 10s; parked chat tails still get their full `timeout` for read/call.
            .connectTimeout(timeout.coerceIn(1, if (download) 15_000 else 5_000), TimeUnit.MILLISECONDS)
            .writeTimeout(timeout.coerceIn(1, 5_000), TimeUnit.MILLISECONDS)
            .readTimeout(timeout.coerceAtLeast(1), TimeUnit.MILLISECONDS)
            .callTimeout(if (download) 0 else timeout.coerceAtLeast(1), TimeUnit.MILLISECONDS)
            .build().also { clients.add(it) }
    }

    @Synchronized private fun evictPool() {
        trustedPool?.evictAll()
    }

    @Synchronized private fun release(client: OkHttpClient) {
        clients.remove(client)
        if (closed.get() || client.connectionPool !== trustedPool) client.connectionPool.evictAll()
    }

    internal fun recordTerminalTiming(stage: TerminalTimingStage, started: Long) {
        terminalTiming?.invoke(TerminalTiming(stage, ((System.nanoTime() - started) / 1_000_000).coerceAtLeast(0)))
    }

    private fun http(e: EffectHttpRequest) {
        var client: OkHttpClient? = null
        try {
            val url = secureUrl(e.url, e.tls)
            val active = client(url, e.tls, e.timeout_ms).also { client = it }
            val request = Request.Builder().url(url)
            e.headers.forEach { request.addHeader(it.name, it.value) }
            val body = e.body_base64?.let { Base64.getDecoder().decode(it).toRequestBody() }
            request.method(e.method, body)
            val timingStage = if (terminalTiming == null) null else try {
                when (e.body_base64?.let { CoreJson.parseToJsonElement(Base64.getDecoder().decode(it).decodeToString()) }
                    ?.jsonObject?.get("method")?.jsonPrimitive?.content) {
                    "session.write" -> TerminalTimingStage.WriteHttp
                    "session.tail" -> TerminalTimingStage.TailHttp
                    else -> null
                }
            } catch (_: Exception) { null }
            val started = System.nanoTime()
            fun recordTiming() { timingStage?.let { recordTerminalTiming(it, started) } }
            val call = active.newCall(request.build())
            calls[e.effect_id] = call
            call.enqueue(object : Callback {
                override fun onFailure(call: Call, error: IOException) {
                    recordTiming()
                    calls.remove(e.effect_id); release(active)
                    if (!call.isCanceled()) evictPool()
                    httpDone(e, null, emptyList(), null, if (call.isCanceled()) failure(TransportFailureKind.cancelled, TransportFailureCode.cancelled) else transport(error))
                }
                override fun onResponse(call: Call, response: Response) {
                    try {
                        response.use {
                            val output = ByteArrayOutputStream()
                            val buffer = ByteArray(8192)
                            val input = it.body?.byteStream()
                            if (input != null) while (true) {
                                val count = input.read(buffer)
                                if (count < 0) break
                                if (output.size().toLong() + count > e.max_response_bytes) throw ResponseLimit()
                                output.write(buffer, 0, count)
                            }
                            httpDone(e, it.code, it.headers.map { h -> Header(h.first, h.second) }, Base64.getEncoder().encodeToString(output.toByteArray()), null)
                        }
                    } catch (error: Exception) {
                        if (error !is ResponseLimit) evictPool()
                        httpDone(e, null, emptyList(), null, transport(error))
                    }
                    finally { recordTiming(); calls.remove(e.effect_id); release(active) }
                }
            })
        } catch (error: Exception) { client?.let(::release); httpDone(e, null, emptyList(), null, transport(error)) }
    }

    /**
     * `http_request` semantics (pinned, no redirects/cookies/retries) for a GET whose body stays in
     * [files]; the core receives the status only. Nothing about the file is logged.
     */
    private fun fileFetch(e: EffectFileFetch) {
        var client: OkHttpClient? = null
        fileRequests[e.intent_id] = e.effect_id
        fun done(status: Int?, error: TransportFailure?) {
            fileRequests.remove(e.intent_id, e.effect_id)
            emit { n, w ->
            EventHttpResponse(now_ms=n, wall_time_ms=w, effect_id=e.effect_id, generation=e.generation,
                status=status, headers=emptyList(), body_base64=null, error=error)
            }
        }
        try {
            val url = secureUrl(e.url, e.tls)
            val active = client(url, e.tls, e.timeout_ms).also { client = it }
            val request = Request.Builder().url(url).get()
            e.headers.forEach { request.addHeader(it.name, it.value) }
            val call = active.newCall(request.build())
            calls[e.effect_id] = call
            call.enqueue(object : Callback {
                override fun onFailure(call: Call, error: IOException) {
                    calls.remove(e.effect_id); release(active)
                    evictPool()
                    done(null, if (call.isCanceled()) failure(TransportFailureKind.cancelled, TransportFailureCode.cancelled) else transport(error))
                }
                override fun onResponse(call: Call, response: Response) {
                    try {
                        response.use {
                            if (!it.isSuccessful) { done(it.code, null); return }
                            val body = it.body
                            val audioProbe = e.headers.any { h -> h.name.equals("Range", true) && h.value == "bytes=0-0" }
                            val range = it.header("Content-Range")?.let { value -> Regex("bytes 0-0/([0-9]+)").matchEntire(value) }
                            if (audioProbe && it.code == 206 && range != null && it.header("Accept-Ranges").equals("bytes", true)) {
                                val length = range.groupValues[1].toLong()
                                val validator = it.header("ETag") ?: it.header("Last-Modified")
                                val source = RangeAudioSource(length) { offset, count ->
                                    val rangeClient = client(url, e.tls, 30_000)
                                    try {
                                        val builder = Request.Builder().url(url).get()
                                        e.headers.filterNot { h -> h.name.equals("Range", true) }.forEach { h -> builder.addHeader(h.name, h.value) }
                                        builder.header("Range", "bytes=$offset-${offset + count - 1}")
                                        validator?.let { tag -> builder.header("If-Range", tag) }
                                        val rangeCall = rangeClient.newCall(builder.build())
                                        calls[e.effect_id + ":audio"] = rangeCall
                                        rangeCall.execute().use { response ->
                                            if (response.code != 206 || response.header("Content-Range") != "bytes $offset-${offset + count - 1}/$length") throw IOException("audio_range_rejected")
                                            val data = ByteArray(count)
                                            val input = response.body?.byteStream() ?: throw IOException("audio_range_empty")
                                            var read = 0
                                            while (read < count) { val n = input.read(data, read, count - read); if (n < 0) throw IOException("audio_range_short"); read += n }
                                            data
                                        }
                                    } finally { calls.remove(e.effect_id + ":audio"); release(rangeClient) }
                                }
                                source.onClose = { calls.remove(e.effect_id + ":audio")?.cancel() }
                                files.put(e.intent_id, FileBody(source, it.header("Content-Type")))
                                done(it.code, null)
                                return
                            }
                            // Without ranges a video could only be pulled whole: refuse it; the viewer still offers Download.
                            if (audioProbe && it.code == 200 && (url.encodedPath == "/api/attachment/video" ||
                                    url.queryParameter("path").orEmpty().substringAfterLast('.', "").lowercase() in setOf("mp4", "m4v", "mov"))) throw ResponseLimit()
                            if (e.max_response_bytes == 0L) {
                                val file = try { java.io.File.createTempFile("verde-download-", ".tmp") } catch (_: IOException) { throw FileWriteFailure() }
                                try {
                                    val output = try { file.outputStream() } catch (_: IOException) { throw FileWriteFailure() }
                                    output.use { target -> body?.byteStream()?.use { input ->
                                        val buffer = ByteArray(64 * 1024)
                                        while (true) {
                                            val count = input.read(buffer)
                                            if (count < 0) break
                                            try { target.write(buffer, 0, count) } catch (_: IOException) { throw FileWriteFailure() }
                                        }
                                    } }
                                    if (call.isCanceled()) throw IOException()
                                    files.put(e.intent_id, FileBody(file, it.header("Content-Type")))
                                } catch (error: Exception) { file.delete(); throw error }
                            } else {
                                if (body != null && body.contentLength() > e.max_response_bytes) throw ResponseLimit()
                                val output = ByteArrayOutputStream()
                                val buffer = ByteArray(64 * 1024)
                                val input = body?.byteStream()
                                if (input != null) while (true) {
                                    val count = input.read(buffer)
                                    if (count < 0) break
                                    if (output.size().toLong() + count > e.max_response_bytes) throw ResponseLimit()
                                    output.write(buffer, 0, count)
                                }
                                if (call.isCanceled()) throw IOException()
                                files.put(e.intent_id, FileBody(output.toByteArray(), it.header("Content-Type")).also { body ->
                                    body.previewAccess = PreviewAccess { path, method, range, register ->
                                        val target = url.newBuilder().setQueryParameter("path", path).setQueryParameter("download", "1").build()
                                        val assetClient = client(target, e.tls, 30_000)
                                        try {
                                            val builder = Request.Builder().url(target).method(method, null)
                                            e.headers.filterNot { h -> h.name.equals("Range", true) }.forEach { h -> builder.addHeader(h.name, h.value) }
                                            range?.let { value -> builder.header("Range", value) }
                                            builder.header("Accept-Encoding", "identity")
                                            assetClient.newCall(builder.build()).also(register).execute()
                                        } finally { release(assetClient) }
                                    }
                                })
                            }
                            done(it.code, null)
                        }
                    } catch (error: Exception) {
                        done(null, if (call.isCanceled()) failure(TransportFailureKind.cancelled, TransportFailureCode.cancelled) else transport(error))
                    } catch (_: OutOfMemoryError) {
                        // Reported like the size cap: the viewer shows "too large".
                        done(null, transport(ResponseLimit()))
                    } finally { calls.remove(e.effect_id); release(active) }
                }
            })
        } catch (error: Exception) { client?.let(::release); done(null, transport(error)) }
    }

    private val attempts = ConcurrentHashMap<String, DownloadAttempt>()

    /** One `download_fetch`. The core's answer to its response decides whether a byte is written. */
    private inner class DownloadAttempt(val effect: EffectDownloadFetch) {
        private val decision = java.util.concurrent.LinkedBlockingQueue<java.util.Optional<EffectDownloadWrite>>()
        @Volatile var call: Call? = null
        @Volatile var stopped = false
        @Volatile private var deleted = false
        fun write(permission: EffectDownloadWrite) { decision.offer(java.util.Optional.of(permission)) }
        fun stop() { stopped = true; decision.offer(java.util.Optional.empty()); call?.cancel() }
        fun delete() { deleted = true; stop() }
        /** Waits for `download_write`; null once the attempt was stopped instead. */
        fun permission(): EffectDownloadWrite? = decision.take().orElse(null)?.takeUnless { stopped }
        /** Under the same lock as [delete]'s file removal, so a deleted file is never created again. */
        fun open(store: DownloadFiles, write: EffectDownloadWrite): DownloadFiles.Writer? = synchronized(store) {
            if (stopped) null else store.open(effect.download_id, write.offset, write.total, write.validator)
        }
        fun done(position: Long, error: TransportFailure?) {
            attempts.remove(effect.effect_id)
            if (deleted) return
            val result = if (stopped) failure(TransportFailureKind.cancelled, TransportFailureCode.cancelled) else error
            emit { n, w -> EventDownloadDone(now_ms=n, wall_time_ms=w, effect_id=effect.effect_id, position=position, error=result) }
        }
    }

    /**
     * One GET of a resumable download into its private partial file (core-api.md §13). Pinned like
     * every request, no redirects and no retries of its own; it ends only when nothing arrives.
     */
    private fun download(e: EffectDownloadFetch) {
        val attempt = DownloadAttempt(e)
        attempts[e.effect_id] = attempt
        var client: OkHttpClient? = null
        try {
            val store = downloads ?: throw FileWriteFailure()
            val url = secureUrl(e.url, e.tls)
            val active = client(url, e.tls, e.idle_timeout_ms, download = true).also { client = it }
            val request = Request.Builder().url(url).get()
            e.headers.forEach { request.addHeader(it.name, it.value) }
            val call = active.newCall(request.build())
            attempt.call = call
            call.enqueue(object : Callback {
                override fun onFailure(call: Call, error: IOException) { release(active); attempt.done(e.offset, transport(error)) }
                override fun onResponse(call: Call, response: Response) {
                    var position = e.offset
                    val error = try { response.use { receive(attempt, store, it) { at -> position = at } }; null }
                        catch (_: DownloadFiles.StalePartial) { position = 0; failure(TransportFailureKind.network, TransportFailureCode.reset) }
                        catch (error: Exception) { transport(error) }
                    release(active)
                    attempt.done(position, error)
                }
            })
            if (attempt.stopped) call.cancel()
        } catch (error: Exception) { client?.let(::release); attempt.done(e.offset, transport(error)) }
    }

    private fun receive(attempt: DownloadAttempt, store: DownloadFiles, response: Response, moved: (Long) -> Unit) {
        val id = attempt.effect.effect_id
        val headers = response.headers.map { Header(it.first, it.second) }
        emit { n, w -> EventDownloadResponse(now_ms=n, wall_time_ms=w, effect_id=id, status=response.code, headers=headers) }
        val write = attempt.permission() ?: return
        val input = response.body?.byteStream() ?: throw IOException()
        // Before opening: after a restart at zero the old bytes no longer count, whatever happens next.
        moved(write.offset)
        val output = try { attempt.open(store, write) } catch (stale: DownloadFiles.StalePartial) { throw stale }
            catch (_: IOException) { throw FileWriteFailure() } ?: return
        var position = write.offset
        try {
            val buffer = ByteArray(64 * 1024)
            var reported = now()
            while (true) {
                val count = input.read(buffer)
                if (count < 0) break
                try { output.write(buffer, count) } catch (_: IOException) { throw FileWriteFailure() }
                position += count
                moved(position)
                val at = now()
                if (at - reported >= write.progress_interval_ms) {
                    reported = at
                    val reached = position
                    emit { n, w -> EventDownloadProgress(now_ms=n, wall_time_ms=w, effect_id=id, position=reached) }
                }
            }
        } finally { try { output.close() } catch (_: IOException) { } }
    }

    private fun httpDone(e: EffectHttpRequest, status: Int?, headers: List<Header>, body: String?, error: TransportFailure?) = emit { n,w ->
        EventHttpResponse(now_ms=n, wall_time_ms=w, effect_id=e.effect_id, generation=e.generation, status=status, headers=headers, body_base64=body, error=error)
    }

    private inner class SocketState(val effect: EffectWsOpen, val client: OkHttpClient) {
        lateinit var socket: WebSocket
        private val sequence = socketSequence.incrementAndGet()
        private val started = System.nanoTime()
        private val messages = AtomicLong()
        private var lastTraffic = 0L
        fun trace(event: SocketTraceEvent, code: Int? = null, failure: TransportFailureCode? = null) {
            socketTrace(SocketTrace(sequence, event, (System.nanoTime() - started) / 1_000_000, messages.get(), code, failure))
        }
        fun traffic() {
            messages.incrementAndGet()
            val now = System.nanoTime()
            if (now - lastTraffic >= 10_000_000_000L) { lastTraffic = now; trace(SocketTraceEvent.Traffic) }
        }
        val finished = AtomicBoolean(false)
        fun finish(code: Int?, clean: Boolean, error: TransportFailure?, source: SocketTraceEvent = SocketTraceEvent.Failure) {
            if (!finished.compareAndSet(false, true)) return
            trace(source, code, error?.code)
            sockets.remove(effect.effect_id)
            if (::socket.isInitialized) socket.cancel()
            release(client)
            emit { n,w -> EventWsClosed(now_ms=n, wall_time_ms=w, socket_id=effect.effect_id, generation=effect.generation, code=code, clean=clean, error=error) }
        }
    }

    private fun websocket(e: EffectWsOpen) {
        var active: OkHttpClient? = null
        try {
            val url = secureUrl(e.url, e.tls)
            // OkHttp 4.12 exits callTimeout at upgrade (Exchange.newWebSocketStreams).
            // Keep establishment bounded; this is not the lifetime of an open socket.
            active = client(url, e.tls, 30_000)
            val state = SocketState(e, active)
            state.trace(SocketTraceEvent.Starting)
            val request = Request.Builder().url(url).header("Sec-WebSocket-Protocol", e.protocols.joinToString(", ")).build()
            state.socket = active.newWebSocket(request, object : WebSocketListener() {
                override fun onOpen(webSocket: WebSocket, response: Response) {
                    val protocol = response.header("Sec-WebSocket-Protocol") ?: ""
                    if (protocol !in e.protocols || protocol.startsWith("verde.ticket.")) {
                        state.finish(null, false, failure(TransportFailureKind.network, TransportFailureCode.unknown), SocketTraceEvent.InvalidProtocol); return
                    }
                    state.trace(SocketTraceEvent.Open)
                    emit { n,w -> EventWsOpen(now_ms=n, wall_time_ms=w, socket_id=e.effect_id, generation=e.generation, protocol=protocol) }
                }
                override fun onMessage(webSocket: WebSocket, text: String) {
                    if (text.toByteArray().size.toLong() > e.max_message_bytes) {
                        state.finish(1009, false, failure(TransportFailureKind.resource, TransportFailureCode.resource), SocketTraceEvent.Oversized); return
                    }
                    state.traffic()
                    if (!state.finished.get()) emit { n,w -> EventWsMessage(now_ms=n, wall_time_ms=w, socket_id=e.effect_id, generation=e.generation, text=text) }
                }
                override fun onMessage(webSocket: WebSocket, bytes: ByteString) {
                    state.finish(1003, false, failure(TransportFailureKind.network, TransportFailureCode.unknown), SocketTraceEvent.Binary)
                }
                override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                    // 1005 means the peer sent an empty close frame; it is a
                    // local sentinel and must never be echoed onto the wire.
                    webSocket.close(if (code == 1005) 1000 else code, null)
                }
                override fun onClosed(webSocket: WebSocket, code: Int, reason: String) { state.finish(code, true, null, SocketTraceEvent.PeerClose) }
                override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                    evictPool()
                    response?.close(); state.finish(null, false, transport(t))
                }
            })
            sockets[e.effect_id] = state
            if (state.finished.get()) { sockets.remove(e.effect_id, state); state.socket.cancel() }
        } catch (error: Exception) {
            active?.let(::release)
            emit { n,w -> EventWsClosed(now_ms=n, wall_time_ms=w, socket_id=e.effect_id, generation=e.generation, code=null, clean=false, error=transport(error)) }
        }
    }

    private val probes = ConcurrentHashMap.newKeySet<Socket>()
    private fun probe(e: EffectTlsProbe) { scope.launch {
        // A fresh TLS probe starts a clean reconnect; evict any half-open pooled sockets.
        evictPool()
        var pin = ""
        var trusted = false
        var error: TransportFailure? = null
        try {
            val url = e.origin.toHttpUrl()
            require(url.isHttps && url.encodedPath == "/" && url.query == null && url.fragment == null && url.username.isEmpty() && url.password.isEmpty())
            val raw = Socket()
            probes.add(raw)
            try {
                raw.connect(InetSocketAddress(url.host, url.port), 15_000)
                val socket = baseClient.sslSocketFactory.createSocket(raw, url.host, url.port, true) as SSLSocket
                socket.soTimeout = 15_000
                socket.sslParameters = socket.sslParameters.apply { endpointIdentificationAlgorithm = "HTTPS" }
                socket.startHandshake()
                // The handshake sends no HTTP headers, pairing material or credential bytes.
                val certificate = socket.session.peerCertificates.first() as X509Certificate
                pin = java.security.MessageDigest.getInstance("SHA-256").digest(certificate.publicKey.encoded)
                    .joinToString("") { "%02x".format(it) }
                trusted = true
            } finally { probes.remove(raw); raw.close() }
        } catch (cause: Exception) { pin = ""; trusted = false; error = transport(cause) }
        emit { n,w -> EventTlsPeer(now_ms=n, wall_time_ms=w, effect_id=e.effect_id, generation=e.generation, origin=e.origin, spki_sha256=pin, system_trusted=trusted, error=error) }
    } }

    override fun close() {
        if (!closed.compareAndSet(false, true)) return
        completion = null
        calls.values.forEach { it.cancel() }; calls.clear()
        attempts.values.forEach { it.stop() }
        sockets.values.forEach { it.trace(SocketTraceEvent.ExecutorClosed); it.socket.cancel() }; sockets.clear()
        probes.forEach { try { it.close() } catch (_: IOException) {} }; probes.clear()
        timers.values.forEach { it.cancel() }; timers.clear()
        storage.close(); scope.cancel()
        files.clear()
        clients.forEach { it.connectionPool.evictAll() }; clients.clear()
        synchronized(this) { trustedPool?.evictAll(); trustedPool = null; poolKey = null }
        networkDispatcher.executorService.shutdown()
    }

    private class FileWriteFailure : IOException()
    private class ResponseLimit : IOException()
    private fun failure(kind: TransportFailureKind, code: TransportFailureCode) = TransportFailure(kind, code)
    private fun transport(error: Throwable): TransportFailure = classifyTransportFailure(error)

    companion object {
        /**
         * Classifies platform/OkHttp/Conscrypt exceptions without ever leaking peer text.
         * On Android, Conscrypt raises [SSLException] / [SSLHandshakeException] for transient
         * TCP resets, peer closes, and read timeouts over TLS sockets as well as genuine
         * certificate failures. Only real trust/pin/hostname/certificate errors map to `tls`;
         * socket drops map to retryable `network` / `timeout` so a transient Tailscale or radio
         * blip never permanently blocks the host until force-close.
         */
        internal fun classifyTransportFailure(error: Throwable): TransportFailure = when (error) {
            is FileWriteFailure -> TransportFailure(TransportFailureKind.resource, TransportFailureCode.unavailable)
            is ResponseLimit -> TransportFailure(TransportFailureKind.resource, TransportFailureCode.resource)
            is SSLPeerUnverifiedException -> TransportFailure(
                TransportFailureKind.tls,
                if (error.message?.startsWith("Certificate pinning failure!") == true) TransportFailureCode.pin_mismatch
                else TransportFailureCode.hostname,
            )
            is SSLException -> classifySslFailure(error)
            is SocketTimeoutException -> TransportFailure(TransportFailureKind.timeout, TransportFailureCode.timeout)
            is IllegalArgumentException -> TransportFailure(TransportFailureKind.tls, TransportFailureCode.pin_mismatch)
            else -> TransportFailure(TransportFailureKind.network, TransportFailureCode.unknown)
        }

        private fun classifySslFailure(error: SSLException): TransportFailure {
            val chain = generateSequence<Throwable>(error) { it.cause }.take(16).toList()
            if (chain.any {
                    it is java.security.cert.CertificateException ||
                        it is java.security.cert.CertPathValidatorException ||
                        it is java.security.cert.CertPathBuilderException
                }) {
                return TransportFailure(TransportFailureKind.tls, TransportFailureCode.certificate)
            }
            if (chain.any { it is SocketTimeoutException }) {
                return TransportFailure(TransportFailureKind.timeout, TransportFailureCode.timeout)
            }
            if (chain.any {
                    it is java.io.EOFException ||
                        it is java.net.SocketException ||
                        it is java.io.InterruptedIOException
                }) {
                return TransportFailure(TransportFailureKind.network, TransportFailureCode.reset)
            }
            val msg = error.message.orEmpty()
            val transientDrop = msg.contains("Connection closed by peer", ignoreCase = true) ||
                msg.contains("Connection reset", ignoreCase = true) ||
                msg.contains("Software caused connection abort", ignoreCase = true) ||
                msg.contains("Broken pipe", ignoreCase = true) ||
                msg.contains("Network is unreachable", ignoreCase = true) ||
                msg.contains("I/O error during system call", ignoreCase = true) ||
                msg.contains("unexpected end of stream", ignoreCase = true)
            if (transientDrop) return TransportFailure(TransportFailureKind.network, TransportFailureCode.reset)
            if (error is SSLHandshakeException || error is SSLProtocolException) {
                return TransportFailure(TransportFailureKind.tls, TransportFailureCode.certificate)
            }
            return TransportFailure(TransportFailureKind.network, TransportFailureCode.reset)
        }
    }
}

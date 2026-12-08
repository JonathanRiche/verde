package dev.verdeai.app

import dev.verdeai.core.*
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.*
import kotlinx.serialization.builtins.serializer
import kotlinx.serialization.json.JsonElement
import okhttp3.OkHttpClient
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.atomic.AtomicLong
import kotlin.random.Random

/**
 * Android stage of live reply streaming: each tail page the core applies announces the
 * `thread:` view; [CoreHost] reads it on the core thread (through `thread_live:` once it holds the
 * transcript), [threadViews] decodes it, and the streaming row's markdown parse is a further
 * core-thread query.
 */
class StreamingPipelineTest {
    private class MemoryStore : SecureStore {
        override suspend fun get(key: String): String? = null
        override suspend fun put(key: String, value: String) {}
        override suspend fun delete(key: String) {}
    }

    /**
     * Stands in for the native core: every event is one applied tail page. Answers `thread_live:`
     * like the core (rows after `live_from`, digest of the rows before) unless [live] is false,
     * as an older core does.
     */
    private class StreamCore(private val head: String, private val saved: List<String>, private val live: Boolean) : CoreBridge {
        @Volatile var body = ""
        @Volatile var liveReads = 0
        @Volatile var fullReads = 0
        private val savedJson = saved.joinToString(",")
        override fun create(config: ByteArray): Long = 1
        override fun handle(host: Long, event: ByteArray): ByteArray =
            CoreJson.encodeToString(EffectBatch.serializer(), EffectBatch(1, "1",
                listOf(EffectStateChanged("view", "1", "1", listOf(SELECTOR))))).encodeToByteArray()
        private fun streaming() = CoreJson.encodeToString(ChatRow.serializer(), ChatRow("turn:t:msg:1", "assistant", body = body, delivery = "streaming"))
        override fun query(host: Long, selector: String): ByteArray = when {
            selector == SELECTOR -> { fullReads++; (head + "[" + (if (saved.isEmpty()) "" else "$savedJson,") + streaming() + "]}}").encodeToByteArray() }
            selector == LIVE && live -> { liveReads++; (head + "[" + streaming() + """],"live_from":${saved.size},"prefix_digest":"0123456789abcdef"}}""").encodeToByteArray() }
            selector.startsWith("{") -> MARKDOWN
            else -> """{"api_version":1,"revision":"1","data":null,"error":{"code":"not_found","message":""}}""".encodeToByteArray()
        }
        override fun free(host: Long) {}
    }

    private data class Result(val final: String, val full: String, val liveReads: Int, val fullReads: Int)

    private fun play(rows: Int, rowBytes: Int, toolBytes: List<Int>, live: Boolean, deltas: Int, seed: Int): Result = runBlocking {
        val head = buildString {
            append("""{"api_version":1,"revision":"1","error":null,"data":{"thread":""")
            append(CoreJson.encodeToString(ThreadSummary.serializer(), ThreadSummary("w", "t", "Bench", "codex", null, null, true, false, null, "running", "today")))
            append(""","page":{"has_older":false,"cursor":null,"loading":false},"turn":{"turn_id":"t","status":"running"},"approval":null,"usage":null,"stale":false,"error":null,"rows":""")
        }
        val prose = "Lorem ipsum dolor sit amet, consectetur.\n".repeat(rowBytes / 41 + 1).take(rowBytes)
        val saved = List(rows) { i -> CoreJson.encodeToString(ChatRow.serializer(), ChatRow("r$i", if (i % 2 == 0) "user" else "assistant", body = prose)) } +
            toolBytes.mapIndexed { j, size ->
                val out = String(CharArray(size) { i -> if (i % 80 == 79) '\n' else 'x' })
                CoreJson.encodeToString(ChatRow.serializer(), ChatRow("tool$j", "system", kind = "tool", author = "Bash", body = out,
                    tool = ChatTool("call-$j", "execute", "completed", output = out)))
            }
        val core = StreamCore(head, saved, live)
        val clock = AtomicLong(10)
        val executor = EffectExecutor(MemoryStore(), "test", { clock.incrementAndGet() }, { 1000 }, baseClient = OkHttpClient())
        val host = CoreHost.create(Config(1, "test", "Test", null, null, 1, "01234567890123456789012345678901", 1uL), executor, core)
        val random = Random(seed)
        val pieces = List(deltas) { String(CharArray(random.nextInt(5, 41)) { "abcdefghij klmnopqrstu vwxyz,."[random.nextInt(30)] }) }
        val full = pieces.joinToString("")
        val ends = IntArray(deltas).also { var n = 0; pieces.forEachIndexed { i, p -> n += p.length; it[i] = n } }
        var lastShown = 0
        val done = CompletableDeferred<Unit>()
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        try {
            val bodies = transcriptBodies(host.views, SELECTOR)
            // MarkdownText: let one parse finish, then take the newest body (a core-thread query).
            scope.launch {
                bodies.conflate().collect { body ->
                    host.query("""{"utility":"markdown","text":${CoreJson.encodeToString(String.serializer(), body)}}""")
                    lastShown = body.length
                    if (body.length == full.length) done.complete(Unit)
                }
            }
            for (i in 0 until deltas) {
                core.body = full.substring(0, ends[i])
                host.send { n, w -> EventForeground(now_ms = n, wall_time_ms = w) }
            }
            withTimeout(10_000) { done.await() }
            val last = host.views.value[SELECTOR]!!
            val liveReads = core.liveReads
            val fullReads = core.fullReads
            // The live merge equals a fresh full read of the same state.
            assertEquals(CoreJson.parseToJsonElement(core.query(1, SELECTOR).decodeToString()), last)
            Result(full.substring(0, lastShown), full, liveReads, fullReads)
        } finally {
            scope.cancel()
            host.close()
        }
    }

    @Test fun shortTranscriptFollowsEachPage() {
        for (live in listOf(false, true)) {
            val r = play(rows = 6, rowBytes = 120, toolBytes = emptyList(), live = live, deltas = 12, seed = 7)
            assertEquals(r.full, r.final)
            if (live) {
                assertEquals(1, r.fullReads)
                assertTrue("live reads ${r.liveReads}", r.liveReads >= 12)
            } else {
                assertEquals(0, r.liveReads)
            }
        }
    }

    @Test fun largeTranscriptReadsOnlyTheLiveRowsPerPage() {
        val after = play(rows = 40, rowBytes = 200, toolBytes = listOf(4096, 2048), live = true, deltas = 12, seed = 11)
        assertEquals(after.full, after.final)
        // One full read to start, then only the live rows.
        assertEquals(1, after.fullReads)
        assertTrue("live reads ${after.liveReads}", after.liveReads >= 12)
    }

    /** The streaming reply's body as [TranscriptModel] receives it ([threadViews]). */
    private fun transcriptBodies(views: StateFlow<Map<String, JsonElement>>, selector: String): Flow<String> =
        threadViews(views, selector, "composer:bench")
            .mapNotNull { (view, _) -> view?.rows?.lastOrNull { it.role == "assistant" && it.delivery == "streaming" }?.body }

    private companion object {
        const val SELECTOR = "thread:bench"
        const val LIVE = "thread_live:bench"
        val MARKDOWN = """{"api_version":1,"revision":"1","data":{"nodes":[]},"error":null}""".encodeToByteArray()
    }
}

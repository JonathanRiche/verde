package dev.verdeai.app

import kotlin.math.ceil
import kotlin.math.exp
import kotlin.math.max
import kotlin.math.min

/**
 * Desktop-parity per-frame exponential reveal smoother (`chat_controller.zig:72-103`) and
 * fence-aware paragraph splitter so streaming text flows smoothly at display refresh rate
 * even when WAN tail pages or chunky providers arrive in 50–150 ms bursts.
 */
internal const val STREAM_REVEAL_TAU_MS: Float = 140f
internal const val STREAM_REVEAL_MIN_CHARS_PER_MS: Float = 0.09f
internal const val STREAM_REVEAL_MAX_BACKLOG: Int = 4096

/**
 * Advances [revealed] toward [total] for a display frame of [dtMs] milliseconds.
 * - Snaps immediately past [maxBacklog] so long catch-up bursts never lag behind.
 * - Starts visibly on the very first frame once `total > 0`.
 * - Smoothly eases multi-word bursts with an exponential time constant ([tauMs])
 *   plus a steady minimum cadence ([minCharsPerMs], 90 chars/sec floor).
 */
internal fun streamRevealStep(
    revealed: Int,
    total: Int,
    dtMs: Float,
    tauMs: Float = STREAM_REVEAL_TAU_MS,
    minCharsPerMs: Float = STREAM_REVEAL_MIN_CHARS_PER_MS,
    maxBacklog: Int = STREAM_REVEAL_MAX_BACKLOG,
): Int {
    if (total <= 0) return 0
    if (revealed >= total) return total
    val backlog = total - revealed
    if (backlog > maxBacklog) return total
    val clampedDt = dtMs.coerceIn(1f, 64f)
    if (revealed <= 0) {
        val initial = ceil(max(1f, minCharsPerMs * clampedDt)).toInt()
        return min(total, initial)
    }
    val alpha = 1.0 - exp((-clampedDt / tauMs).toDouble())
    val expStep = backlog.toDouble() * alpha
    val minStep = (minCharsPerMs * clampedDt).toDouble()
    val advance = ceil(max(1.0, max(expStep, minStep))).toInt()
    return min(total, revealed + advance)
}

/**
 * Ensures a UTF-16 cut index into [text] never splits a surrogate pair (e.g. emoji).
 */
internal fun utf16SafeBoundary(text: String, index: Int): Int {
    val clamped = index.coerceIn(0, text.length)
    if (clamped == 0 || clamped == text.length) return clamped
    return if (Character.isHighSurrogate(text[clamped - 1]) && Character.isLowSurrogate(text[clamped])) {
        min(text.length, clamped + 1)
    } else {
        clamped
    }
}

/**
 * Splits streaming Markdown [text] into `(stablePrefix, activeTail)` at the last safe top-level
 * blank line (`\n\n`) outside fenced code blocks (` ``` ` / `~~~`).
 *
 * Settled paragraphs in `stablePrefix` stay stable across streaming ticks and hit the LRU
 * markdown cache at 100%, while only the short `activeTail` re-parses as new tokens flow in.
 */
internal fun splitStreamingMarkdown(text: String): Pair<String, String> {
    if (text.isEmpty()) return "" to ""
    var fenceChar: Char? = null
    var fenceLen = 0
    var lastSplit = -1
    var i = 0
    val n = text.length
    var prevBlank = false
    while (i < n) {
        val lineEnd = text.indexOf('\n', i).let { if (it < 0) n else it }
        val line = text.substring(i, lineEnd)
        val trimmed = line.trimStart(' ', '\t', '>')
        if (fenceChar == null) {
            if (trimmed.startsWith("```") || trimmed.startsWith("~~~")) {
                val ch = trimmed[0]
                var count = 0
                while (count < trimmed.length && trimmed[count] == ch) count++
                fenceChar = ch
                fenceLen = count
                prevBlank = false
            } else if (trimmed.isEmpty()) {
                // Blank line outside any fence: split right after the newline if more content follows.
                if (!prevBlank && lineEnd < n - 1) {
                    lastSplit = lineEnd + 1
                }
                prevBlank = true
            } else {
                prevBlank = false
            }
        } else {
            val ch = fenceChar
            if (trimmed.isNotEmpty() && trimmed[0] == ch) {
                var count = 0
                while (count < trimmed.length && trimmed[count] == ch) count++
                if (count >= fenceLen && trimmed.substring(count).isBlank()) {
                    fenceChar = null
                    fenceLen = 0
                }
            }
            prevBlank = false
        }
        i = if (lineEnd < n) lineEnd + 1 else n
    }
    if (lastSplit <= 0 || lastSplit >= n) return "" to text
    val stable = text.substring(0, lastSplit).trimEnd('\n')
    val tail = text.substring(lastSplit)
    if (stable.isEmpty() || tail.isEmpty()) return "" to text
    return stable to tail
}

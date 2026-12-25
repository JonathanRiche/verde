package dev.verdeai.app

import dev.verdeai.core.ChatApprovalRequest

/*
 * Approving by voice: a yes counts only for the request whose whole command was read out. The app
 * checks that itself, against what the voice said and what was played. A request that can't be read
 * out is approved in its chat. Same rules as the desktop (`live_voice/read_out.zig`) and iPhone.
 */

/**
 * What to say about a request. [required] has to be heard before a yes counts, one part per line;
 * null means only a no. [command] is set when it can be said.
 */
internal data class ApprovalOffer(val say: String, val required: String? = null, val command: String? = null)

private const val READ_OUT_LIMIT = 200
private const val ELSEWHERE = " Open the chat to approve it. I can deny it for you."

internal fun approvalOffer(request: ChatApprovalRequest?): ApprovalOffer {
    if (request == null) return ApprovalOffer("I can't see what this request would run.$ELSEWHERE")
    if (!request.whole || request.text.isEmpty()) return ApprovalOffer("This request is incomplete.$ELSEWHERE")
    if (request.kind != "command") return ApprovalOffer("This request has to be read in the chat.$ELSEWHERE")
    val required = (listOf(request.text) + request.notes).joinToString("\n")
    if (required.toByteArray().size > READ_OUT_LIMIT || '\n' in request.text) return ApprovalOffer("This request is too long to read out.$ELSEWHERE")
    // Letters of other scripts can sound like the usual ones.
    if (!request.exact || request.warnings.isNotEmpty() || !required.all { it == '\n' || it in ' '..'~' })
        return ApprovalOffer("This request has characters I can't read out.$ELSEWHERE")
    val lines = buildList {
        add("${request.speaker} wants to run: ${request.text}")
        addAll(request.notes)
        request.says?.takeIf { it.toByteArray().size <= READ_OUT_LIMIT }?.let { add("${request.speaker} says: $it") }
        add("Allow it?")
    }
    return ApprovalOffer(lines.joinToString("\n"), required, request.text)
}

/** The request last spoken about, and how far that got. Times are milliseconds of one steady clock. */
internal class ApprovalReading {
    enum class Answer {
        /** Read out in full, and the person has spoken since. */
        Counts,
        /** Read out in full, but nobody has answered yet. */
        Wait,
        /** Not read out in full. */
        Unread,
        /** It can't be, so only a no counts. */
        Never,
    }
    private enum class State { Reading, Read, Answered }

    var chat = ""; private set
    /** Names the request; null when none was spoken about. */
    var request: String? = null; private set
    private var required: String? = null
    private var tries = 0
    private var state = State.Reading
    private var heard = ""
    /** The current answer was cut off; what it still sends isn't played. */
    private var cut = false
    /** All of it was said. It counts once its audio was played. */
    private var complete = false
    private var playsUntil = 0.0

    fun offer(chat: String, request: String, required: String?) {
        tries = if (this.request == request) tries + 1 else 0
        this.chat = chat
        this.request = request
        this.required = required.takeIf { tries < TRIES }
        state = State.Reading
        heard = ""
        cut = false
        complete = false
    }

    fun clear() {
        request = null
        tries = 0
    }

    /** Words the voice speaks, as its provider writes them down. */
    fun said(words: String) {
        if (request != null && !cut && !complete && heard.length < 4096) heard += words
    }

    /** 16-bit mono audio that was handed to the speaker. */
    fun audio(bytes: Int, rate: Int, now: Long) {
        playsUntil = maxOf(playsUntil, now.toDouble()) + bytes / 2 * 1000.0 / rate
    }

    /** The voice starts another answer. */
    fun began() {
        cut = false
        if (!complete) heard = ""
    }

    /** The answer's text has ended. Its audio may still be playing. */
    fun ended() {
        cut = false
        if (state == State.Reading && required?.let { heardAll(it, heard) } == true) complete = true
        heard = ""
    }

    /** The person started to speak; what was still to come was not played. */
    fun interrupted(now: Long) {
        userSpoke(now)
        heard = ""
        complete = false
        cut = true
        playsUntil = now.toDouble()
    }

    fun userSpoke(now: Long) {
        settle(now)
        if (state == State.Read) state = State.Answered
    }

    fun answer(now: Long): Answer {
        settle(now)
        if (request == null || required == null) return Answer.Never
        return when (state) {
            State.Answered -> Answer.Counts
            State.Read -> Answer.Wait
            State.Reading -> Answer.Unread
        }
    }

    private fun settle(now: Long) {
        if (state == State.Reading && complete && now >= playsUntil) state = State.Read
    }

    private companion object {
        /** After this many readings that weren't complete it is left to the chat. */
        const val TRIES = 2
    }
}

/** Every part of [required] was said. The first is the command, the others are notes of Verde's. */
internal fun heardAll(required: String, heard: String): Boolean =
    required.split('\n').withIndex().all { (index, part) -> readOut(part, heard, note = index > 0) }

/**
 * [text] was read out with all its characters. A symbol counts when it stands in the transcript or
 * was called by its name. How a note is punctuated isn't spoken.
 */
internal fun readOut(text: String, heard: String, note: Boolean = false): Boolean =
    heard.indices.any { start -> (start == 0 || !isWord(heard[start - 1])) && readFrom(text, heard, start, note) }

private fun readFrom(text: String, heard: String, start: Int, note: Boolean): Boolean {
    var at = start
    for (c in text) {
        val stop = c in STOPS
        if (c == ' ' || (note && stop)) continue
        while (at < heard.length && heard[at] in SPACES) at++
        // A transcript sets stops itself; inside a word they are the command's.
        if (stop && at + 1 < heard.length && heard[at] == c && isWord(heard[at + 1])) { at++; continue }
        while (at < heard.length && (heard[at] in SPACES || heard[at] in STOPS)) at++
        if (at < heard.length && lowered(heard[at]) == lowered(c)) { at++; continue }
        val name = SYMBOL_NAMES[c].orEmpty().firstOrNull { name ->
            val end = at + name.length
            end <= heard.length && name.indices.all { lowered(heard[at + it]) == name[it] } && (end == heard.length || !isWord(heard[end]))
        } ?: return false
        at += name.length
    }
    return at == heard.length || !isWord(heard[at])
}

private const val SPACES = " \n\r\t"
private const val STOPS = ".,:;?!\"'`"

/** Only the 26 usual letters: another one that looks alike is another one. */
private fun lowered(c: Char) = if (c in 'A'..'Z') c + 32 else c
private fun isWord(c: Char) = c in '0'..'9' || lowered(c) in 'a'..'z'

private val SYMBOL_NAMES = mapOf(
    '-' to listOf("dash", "hyphen", "minus"),
    '_' to listOf("underscore"),
    '/' to listOf("slash", "forward slash"),
    '\\' to listOf("backslash"),
    '.' to listOf("dot", "period", "point"),
    ',' to listOf("comma"),
    ':' to listOf("colon"),
    ';' to listOf("semicolon"),
    '?' to listOf("question mark"),
    '!' to listOf("exclamation mark", "exclamation point"),
    '"' to listOf("double quote", "quote"),
    '\'' to listOf("single quote", "apostrophe"),
    '`' to listOf("backtick"),
    '&' to listOf("ampersand", "and"),
    '|' to listOf("pipe"),
    '>' to listOf("greater than"),
    '<' to listOf("less than"),
    '=' to listOf("equals", "equal sign"),
    '+' to listOf("plus"),
    '*' to listOf("star", "asterisk"),
    '$' to listOf("dollar sign", "dollar"),
    '~' to listOf("tilde"),
    '@' to listOf("at"),
    '#' to listOf("hash", "pound"),
    '%' to listOf("percent"),
    '^' to listOf("caret"),
    '(' to listOf("open parenthesis", "open paren"),
    ')' to listOf("close parenthesis", "close paren"),
    '[' to listOf("open bracket"),
    ']' to listOf("close bracket"),
    '{' to listOf("open brace"),
    '}' to listOf("close brace"),
)

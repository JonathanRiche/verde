package dev.verdeai.app

import android.annotation.SuppressLint
import android.content.Context
import android.media.AudioAttributes
import android.media.AudioDeviceInfo
import android.media.AudioFocusRequest
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.AudioTrack
import android.media.MediaRecorder
import android.media.audiofx.AcousticEchoCanceler
import android.media.audiofx.NoiseSuppressor
import android.os.Build
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/*
 * Live voice audio: the microphone (voice-communication source with echo cancellation) and a
 * streaming speaker. Audio is never written to disk or logged.
 */

/** Captures PCM16 mono in [chunkMs] slices on its own thread. */
internal class LiveMic(private val rate: Int, private val chunkMs: Int = 20, private val onChunk: (ByteArray, Float) -> Unit) {
    private val running = AtomicBoolean(false)
    private val stopped = AtomicBoolean(false)
    private val stateLock = Any()
    @Volatile var muted = false
    private var thread: Thread? = null
    private var record: AudioRecord? = null
    private var echo: AcousticEchoCanceler? = null
    private var noise: NoiseSuppressor? = null

    /** Non-blocking cancellation: prevents a queued [start] from opening the mic and stops callbacks. */
    fun cancel() {
        stopped.set(true)
        running.set(false)
    }

    /** False when the microphone could not be opened (permission revoked, in use, unsupported, or stopped). */
    @SuppressLint("MissingPermission") // Callers check RECORD_AUDIO first.
    fun start(): Boolean {
        if (stopped.get()) return false
        if (running.get()) return true
        val chunk = pcmChunkBytes(rate, chunkMs)
        val min = AudioRecord.getMinBufferSize(rate, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
        if (min <= 0) return false
        val created = try {
            AudioRecord(MediaRecorder.AudioSource.VOICE_COMMUNICATION, rate, AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT, maxOf(min, chunk * 4))
        } catch (_: Exception) { return false }
        if (created.state != AudioRecord.STATE_INITIALIZED) { created.release(); return false }
        synchronized(stateLock) {
            if (stopped.get()) { created.release(); return false }
            record = created
        }
        val aec = if (AcousticEchoCanceler.isAvailable()) try { AcousticEchoCanceler.create(created.audioSessionId)?.also { it.setEnabled(true) } } catch (_: Exception) { null } else null
        val ns = if (NoiseSuppressor.isAvailable()) try { NoiseSuppressor.create(created.audioSessionId)?.also { it.setEnabled(true) } } catch (_: Exception) { null } else null
        synchronized(stateLock) {
            if (stopped.get()) {
                aec?.release()
                ns?.release()
                stop()
                return false
            }
            echo = aec
            noise = ns
        }
        try { created.startRecording() } catch (_: Exception) { stop(); return false }
        if (stopped.get()) { stop(); return false }
        running.set(true)
        val captureThread = Thread({
            val buffer = ByteArray(chunk)
            while (running.get() && !stopped.get()) {
                var filled = 0
                while (filled < chunk && running.get() && !stopped.get()) {
                    val read = created.read(buffer, filled, chunk - filled)
                    if (read <= 0) break
                    filled += read
                }
                if (filled == chunk && !muted && running.get() && !stopped.get()) onChunk(buffer.copyOf(), pcmLevel(buffer))
                else if (filled == 0 && running.get() && !stopped.get()) {
                    try { Thread.sleep(5) } catch (_: InterruptedException) { break }
                }
            }
        }, "verde-live-mic")
        synchronized(stateLock) {
            if (stopped.get()) {
                running.set(false)
                stop()
                return false
            }
            thread = captureThread
        }
        captureThread.start()
        return true
    }

    fun stop() {
        stopped.set(true)
        running.set(false)
        val rec: AudioRecord?
        val thr: Thread?
        val aec: AcousticEchoCanceler?
        val ns: NoiseSuppressor?
        synchronized(stateLock) {
            rec = record; record = null
            thr = thread; thread = null
            aec = echo; echo = null
            ns = noise; noise = null
        }
        // Stop AudioRecord before joining the capture thread so a blocked read() returns at once
        // and Android clears the microphone hardware indicator immediately.
        try { rec?.stop() } catch (_: Exception) { }
        thr?.interrupt()
        try { thr?.join(500) } catch (_: InterruptedException) { Thread.currentThread().interrupt() }
        try { rec?.release() } catch (_: Exception) { }
        try { aec?.release() } catch (_: Exception) { }
        try { ns?.release() } catch (_: Exception) { }
    }
}

/** Streams PCM16 mono at [rate]; [flush] drops queued audio at once (barge-in). */
internal class LiveSpeaker(private val rate: Int, private val onLevel: (Float) -> Unit) {
    private val queue = LinkedBlockingQueue<ByteArray>()
    private val running = AtomicBoolean(false)
    private var track: AudioTrack? = null
    private var thread: Thread? = null

    fun start(): Boolean {
        if (running.get()) return true
        val min = AudioTrack.getMinBufferSize(rate, AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_16BIT)
        if (min <= 0) return false
        val created = try {
            AudioTrack.Builder()
                .setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build())
                .setAudioFormat(AudioFormat.Builder().setEncoding(AudioFormat.ENCODING_PCM_16BIT).setSampleRate(rate)
                    .setChannelMask(AudioFormat.CHANNEL_OUT_MONO).build())
                .setTransferMode(AudioTrack.MODE_STREAM)
                .setBufferSizeInBytes(min * 4)
                .build()
        } catch (_: Exception) { return false }
        track = created
        try { created.play() } catch (_: Exception) { created.release(); track = null; return false }
        running.set(true)
        thread = Thread({
            while (running.get()) {
                val chunk = try { queue.poll(50, TimeUnit.MILLISECONDS) } catch (_: InterruptedException) { null }
                if (chunk == null) { onLevel(0f); continue }
                onLevel(pcmLevel(chunk))
                var offset = 0
                while (offset < chunk.size && running.get()) {
                    val wrote = created.write(chunk, offset, chunk.size - offset)
                    if (wrote <= 0) break
                    offset += wrote
                }
            }
        }, "verde-live-speaker").also { it.start() }
        return true
    }

    fun play(pcm: ByteArray) { if (running.get()) queue.offer(pcm) }

    /** Barge-in: drop everything queued and in the track's buffer. */
    fun flush() {
        queue.clear()
        val current = track ?: return
        try { current.pause(); current.flush(); current.play() } catch (_: Exception) { }
        onLevel(0f)
    }

    fun stop() {
        running.set(false)
        queue.clear()
        try { track?.pause(); track?.flush(); track?.stop() } catch (_: Exception) { }
        thread?.interrupt()
        try { thread?.join(500) } catch (_: InterruptedException) { Thread.currentThread().interrupt() }
        thread = null
        try { track?.release() } catch (_: Exception) { }
        track = null
        onLevel(0f)
    }
}

/**
 * Communication mode, routing and audio focus for a live conversation; [release] restores the
 * phone's audio exactly as it was.
 */
internal class LiveAudioRoute(context: Context) {
    private val audio = context.applicationContext.getSystemService(AudioManager::class.java)
    private val focus = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
        .setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build())
        .build()
    private var previousMode = AudioManager.MODE_NORMAL
    private var previousSpeaker = false
    private var active = false

    @Suppress("DEPRECATION")
    fun acquire() {
        val manager = audio ?: return
        if (active) return
        active = true
        manager.requestAudioFocus(focus)
        previousMode = manager.mode
        manager.mode = AudioManager.MODE_IN_COMMUNICATION
        // Communication audio defaults to the earpiece; use a headset if one is connected, else the speaker.
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            val devices = manager.availableCommunicationDevices
            val headset = devices.firstOrNull { it.type in HEADSETS }
            val target = headset ?: devices.firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER }
            if (target != null) manager.setCommunicationDevice(target)
        } else {
            previousSpeaker = manager.isSpeakerphoneOn
            val outputs = manager.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
            if (outputs.none { it.type in HEADSETS }) manager.isSpeakerphoneOn = true
        }
    }

    @Suppress("DEPRECATION")
    fun release() {
        val manager = audio ?: return
        if (!active) return
        active = false
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) manager.clearCommunicationDevice()
            else manager.isSpeakerphoneOn = previousSpeaker
        } catch (_: Exception) { }
        try { manager.mode = previousMode } catch (_: Exception) { }
        try { manager.abandonAudioFocusRequest(focus) } catch (_: Exception) { }
    }

    private companion object {
        val HEADSETS = setOf(AudioDeviceInfo.TYPE_WIRED_HEADSET, AudioDeviceInfo.TYPE_WIRED_HEADPHONES, AudioDeviceInfo.TYPE_BLUETOOTH_SCO,
            AudioDeviceInfo.TYPE_USB_HEADSET, AudioDeviceInfo.TYPE_BLE_HEADSET)
    }
}

/**
 * One serial lane for Live's blocking audio work, plus a hold count on the phone's call routing so
 * overlapping calls (End then Start straight away) share it and only the last one out restores it.
 * Everything queued runs in order, so an ending call's teardown can't land after the next call's setup
 * of the same thing.
 */
internal class LiveAudioLane(private val dispatcher: CoroutineDispatcher, private val acquire: () -> Unit, private val release: () -> Unit) {
    /** Calls holding the route; only touched on [dispatcher]. */
    private var holds = 0

    /** Takes a hold. It runs even if [scope] is cancelled first, so a [drop] always has one to pair with. */
    fun hold(scope: CoroutineScope): Job = scope.launch(NonCancellable + dispatcher) { if (holds++ == 0) acquire() }

    /** Drops a hold after everything queued before it; runs even when the caller is being cancelled. */
    suspend fun drop() = withContext(NonCancellable + dispatcher) { if (holds > 0 && --holds == 0) release() }

    /** Runs [block] on the lane; cancellable while it waits its turn. */
    suspend fun <T> run(block: () -> T): T = withContext(dispatcher) { block() }

    /** Runs [block] on the lane even when the caller is being cancelled (teardown). */
    suspend fun <T> runAlways(block: () -> T): T = withContext(NonCancellable + dispatcher) { block() }

    /** Queues [block] without waiting for it. */
    fun launch(scope: CoroutineScope, block: () -> Unit): Job = scope.launch(dispatcher) { block() }
}

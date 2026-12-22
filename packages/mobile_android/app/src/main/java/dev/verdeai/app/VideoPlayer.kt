package dev.verdeai.app

import android.media.AudioManager
import android.net.Uri
import android.os.Build
import android.view.ViewGroup
import androidx.annotation.OptIn
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.pointer.PointerIcon
import androidx.compose.ui.input.pointer.pointerHoverIcon
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.lifecycle.compose.LifecycleEventEffect
import androidx.lifecycle.Lifecycle
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.BaseDataSource
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.DefaultDataSource
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.ProgressiveMediaSource
import androidx.media3.ui.PlayerView
import dev.verdeai.core.FileBody

internal const val VIDEO_PLAYER_TAG = "video-player"

/** Feeds the player from the viewer's authenticated ranged reads; no URL or credential reaches it. */
@UnstableApi
internal class MediaBodySource(private val source: android.media.MediaDataSource) : BaseDataSource(true) {
    private var uri: Uri? = null
    private var position = 0L
    private var remaining = 0L

    override fun open(spec: DataSpec): Long {
        transferInitializing(spec)
        if (spec.position > source.size) throw androidx.media3.datasource.DataSourceException(PlaybackException.ERROR_CODE_IO_READ_POSITION_OUT_OF_RANGE)
        uri = spec.uri
        position = spec.position
        remaining = (source.size - position).let { if (spec.length == C.LENGTH_UNSET.toLong()) it else minOf(it, spec.length) }
        transferStarted(spec)
        return remaining
    }

    override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
        if (length == 0) return 0
        if (remaining == 0L) return C.RESULT_END_OF_INPUT
        val count = source.readAt(position, buffer, offset, minOf(length.toLong(), remaining).toInt())
        if (count < 0) return C.RESULT_END_OF_INPUT
        position += count
        remaining -= count
        bytesTransferred(count)
        return count
    }

    override fun getUri(): Uri? = uri
    /** The body outlives each open; the viewer closes it. */
    override fun close() { if (uri != null) { uri = null; transferEnded() } }
}

/** A Live, internet or phone call owns the phone's audio. */
internal fun callOwnsAudio(mode: Int) = mode == AudioManager.MODE_IN_COMMUNICATION || mode == AudioManager.MODE_IN_CALL

/** Media audio plays with the ringer on silent, like other video apps. */
@UnstableApi
private val VIDEO_AUDIO = AudioAttributes.Builder().setUsage(C.USAGE_MEDIA).setContentType(C.AUDIO_CONTENT_TYPE_MOVIE).build()

/** Standard player controls. Paused until played unless the user already tapped a play tile. */
@OptIn(UnstableApi::class)
@Composable
internal fun VideoFile(body: FileBody, play: Boolean) {
    val context = LocalContext.current
    var failed by remember(body) { mutableStateOf(false) }
    val audio = remember(context) { context.getSystemService(AudioManager::class.java) }
    val player = remember(body) {
        ExoPlayer.Builder(context).setHandleAudioBecomingNoisy(true)
            // During a call the video plays alongside it and never takes its audio focus.
            .setAudioAttributes(VIDEO_AUDIO, !callOwnsAudio(audio?.mode ?: AudioManager.MODE_NORMAL))
            .build().apply {
                val source = body.audioSource
                val factory: DataSource.Factory = if (source != null) DataSource.Factory { MediaBodySource(source) } else DefaultDataSource.Factory(context)
                val uri = if (source != null) Uri.parse("verde-media://file") else Uri.fromFile(body.file)
                setMediaSource(ProgressiveMediaSource.Factory(factory).createMediaSource(MediaItem.fromUri(uri)))
                playWhenReady = play
                prepare()
            }
    }
    DisposableEffect(player) {
        val listener = object : Player.Listener { override fun onPlayerError(error: PlaybackException) { failed = true } }
        player.addListener(listener)
        onDispose { player.removeListener(listener); player.release() }
    }
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) DisposableEffect(player, audio) {
        val listener = AudioManager.OnModeChangedListener { mode ->
            // Pause first: giving up focus handling would otherwise resume the video into the call.
            if (callOwnsAudio(mode)) player.pause()
            player.setAudioAttributes(VIDEO_AUDIO, !callOwnsAudio(mode))
        }
        audio?.addOnModeChangedListener(context.mainExecutor, listener)
        onDispose { audio?.removeOnModeChangedListener(listener) }
    }
    LifecycleEventEffect(Lifecycle.Event.ON_STOP) { player.pause() }
    if (failed) Box(Modifier.fillMaxSize().padding(24.dp), contentAlignment = Alignment.Center) {
        SelectionContainer(modifier = Modifier.pointerHoverIcon(PointerIcon.Text)) { Text("Can't play this video. Download it to open it in another app.") }
    } else AndroidView(modifier = Modifier.fillMaxSize().testTag(VIDEO_PLAYER_TAG), factory = {
        PlayerView(it).apply {
            layoutParams = ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT)
            setBackgroundColor(android.graphics.Color.BLACK)
            setShowNextButton(false); setShowPreviousButton(false)
            setShowBuffering(PlayerView.SHOW_BUFFERING_WHEN_PLAYING)
            this.player = player
        }
    }, onRelease = { it.player = null })
}

package dev.verdeai.app

import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.heading
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Warning
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.disabled
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.input.pointer.PointerIcon
import androidx.compose.ui.input.pointer.pointerHoverIcon
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.positionOnScreen
import kotlin.math.roundToInt
import android.os.Handler
import android.os.Looper
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.view.ViewTreeObserver
import android.widget.FrameLayout
import androidx.compose.ui.platform.ComposeView
import androidx.compose.ui.window.DialogWindowProvider
import androidx.core.graphics.Insets
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntRect
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Popup
import androidx.compose.ui.window.PopupPositionProvider
import androidx.compose.ui.window.PopupProperties
import dev.verdeai.core.ChatChoice
import dev.verdeai.core.VoiceProvider

internal const val LIVE_PANEL = "companion-live"
internal const val LIVE_PILL = "companion-live-pill"
internal const val LIVE_PILL_CAPTIONS = "companion-live-pill-captions"
internal const val LIVE_CALL_BAR = "companion-live-call-bar"
internal const val COMPANION_LIVE_BUTTON = "companion-live-button"

/** The bar is already Connecting behind the OS dialog, not an active host rendering Idle. */
internal fun permissionLiveUi(ui: LiveUi, awaitingPermission: Boolean): LiveUi =
    if (awaitingPermission && !ui.active) LiveUi(phase = LivePhase.Connecting) else ui

/**
 * What the shell shares while a call is up (or has failed): the call bar, where it ends on screen and
 * the screen's top inset it sits under. Dialogs, sheets and menus use it to keep the bar on top.
 */
@Stable
internal class LiveBarHost(private val content: State<@Composable (top: Dp) -> Unit>) {
    /** Bottom edge of the docked bar on screen, px (0 until laid out). */
    var bottom by mutableIntStateOf(0)
    /** Total height of the docked bar including the status bar inset, px (0 until laid out). */
    var height by mutableIntStateOf(0)
    /** The screen's top inset (status bar, cutout), px. */
    var statusTop by mutableIntStateOf(0)
    /** The view whose window holds the docked bar; it gets no second one. */
    var shellRoot: View? = null

    /** The bar with [top] padding above it. */
    @Composable fun Bar(top: Dp) = content.value(top)
}

internal val LocalLiveBar = compositionLocalOf<LiveBarHost?> { null }

/**
 * Call first inside a dialog's or sheet's content. Each of those is its own window over the app, so
 * the shell's bar would sit under its scrim: this puts the bar at the top of that window too, in the
 * same spot. A full-window modal (a bottom sheet such as the Companion, a full-screen viewer) is laid
 * out below the bar, so its handle and header stay reachable: only its scrim gives way. A card
 * dialog stays centered with the bar floating over the dim. Being in the dialog's own window, the
 * bar is in its Tab order and TalkBack reading order, and Back and Escape still close the dialog.
 */
@Composable
internal fun LiveOverModal() {
    ModalAccessibility()
    if (LocalAppLocked.current) return
    val host = LocalLiveBar.current ?: return
    val view = LocalView.current
    val parent = rememberCompositionContext()
    DisposableEffect(view, host) {
        val decor = view.rootView as? FrameLayout
        if (decor == null || decor === host.shellRoot?.rootView) return@DisposableEffect onDispose { }
        // A dialog's window wraps its card; it fills the screen while the bar is in it, so the bar
        // sits where the shell's does. Compose still centers the card and closes on taps beside it.
        val window = generateSequence(view.parent) { it.parent }.filterIsInstance<DialogWindowProvider>().firstOrNull()?.window
        val size = window?.attributes?.let { it.width to it.height }
        val full = ViewGroup.LayoutParams.MATCH_PARENT to ViewGroup.LayoutParams.MATCH_PARENT
        val card = size != null && size != full
        if (card) window?.setLayout(full.first, full.second)
        val bar = ComposeView(view.context).apply {
            setParentCompositionContext(parent)
            setContent { ModalBar(host, decor) }
        }
        val content = decor.findViewById<ViewGroup>(android.R.id.content)?.takeIf { !card }
        val padding = content?.let { intArrayOf(it.paddingLeft, it.paddingTop, it.paddingRight, it.paddingBottom) }
        val fit = View.OnLayoutChangeListener { _, _, _, _, _, _, _, _, _ ->
            if (content == null || padding == null) return@OnLayoutChangeListener
            val barAt = IntArray(2).also { bar.getLocationInWindow(it) }
            val contentAt = IntArray(2).also { content.getLocationInWindow(it) }
            val top = maxOf(padding[1], barAt[1] + bar.height - contentAt[1])
            if (content.paddingTop != top) content.setPadding(padding[0], top, padding[2], padding[3])
        }
        if (content != null) {
            bar.addOnLayoutChangeListener(fit)
            // The bar covers the status bar, so the modal stops leaving room for it.
            ViewCompat.setOnApplyWindowInsetsListener(content) { _, insets -> withoutTopInsets(insets) }
        }
        decor.addView(bar, FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.TOP))
        content?.let { ViewCompat.requestApplyInsets(it) }
        onDispose {
            // This runs while the dialog is being dismissed, in the middle of Android detaching the
            // window's views: removing one then crashes that walk. Undo on the next main-loop turn.
            mainHandler.post {
                bar.removeOnLayoutChangeListener(fit)
                decor.removeView(bar)
                bar.disposeComposition()
                if (content != null && padding != null) {
                    ViewCompat.setOnApplyWindowInsetsListener(content, null)
                    content.setPadding(padding[0], padding[1], padding[2], padding[3])
                    ViewCompat.requestApplyInsets(content)
                }
                if (card && size != null && decor.isAttachedToWindow) window?.setLayout(size.first, size.second)
            }
        }
    }
}

private val mainHandler by lazy { Handler(Looper.getMainLooper()) }

private val TOP_INSET_TYPES = listOf(WindowInsetsCompat.Type.statusBars(), WindowInsetsCompat.Type.systemBars(),
    WindowInsetsCompat.Type.displayCutout(), WindowInsetsCompat.Type.captionBar(), WindowInsetsCompat.Type.tappableElement(),
    WindowInsetsCompat.Type.systemGestures(), WindowInsetsCompat.Type.mandatorySystemGestures())

/** [insets] with nothing at the top: the call bar is there instead. */
internal fun withoutTopInsets(insets: WindowInsetsCompat): WindowInsetsCompat {
    val builder = WindowInsetsCompat.Builder(insets)
    for (type in TOP_INSET_TYPES) {
        val shown = insets.getInsets(type)
        builder.setInsets(type, Insets.of(shown.left, 0, shown.right, shown.bottom))
        if (type != WindowInsetsCompat.Type.displayCutout()) {
            val stable = insets.getInsetsIgnoringVisibility(type)
            builder.setInsetsIgnoringVisibility(type, Insets.of(stable.left, 0, stable.right, stable.bottom))
        }
    }
    return builder.build()
}

/** The bar in a dialog's window: under the screen's status bar, wherever that window starts. */
@Composable
private fun ModalBar(host: LiveBarHost, decor: View) {
    var windowTop by remember { mutableIntStateOf(0) }
    val density = LocalDensity.current
    Box(Modifier.onGloballyPositioned { windowTop = IntArray(2).also { decor.getLocationOnScreen(it) }[1] }) {
        host.Bar(with(density) { (host.statusTop - windowTop).coerceAtLeast(0).toDp() })
    }
}

/**
 * Call inside a dropdown menu's content. A menu is a popup above everything in its window, and
 * Material moves a tall one wherever it fits, so it can reach the bar: while it does, a copy of the
 * bar floats over the menu in the same spot. The menu keeps the keyboard, as menus do (Escape closes
 * it, and the bar under it is next in Tab order).
 */
@Composable
internal fun LiveOverMenu() {
    if (LocalAppLocked.current) return
    val host = LocalLiveBar.current ?: return
    val view = LocalView.current
    /** The menu window's top on screen; null until it is shown. */
    var menuTop by remember { mutableStateOf<Int?>(null) }
    DisposableEffect(view) {
        val root = view.rootView
        // Checked every frame while the menu is open: popup windows move without a relayout.
        val check = ViewTreeObserver.OnPreDrawListener {
            menuTop = if (root.isAttachedToWindow && root.height > 0) IntArray(2).also { root.getLocationOnScreen(it) }[1] else null
            true
        }
        root.viewTreeObserver.addOnPreDrawListener(check)
        onDispose { root.viewTreeObserver.removeOnPreDrawListener(check) }
    }
    val top = menuTop
    if (top != null && top < host.bottom) ScreenTopPopup { host.Bar(with(LocalDensity.current) { host.statusTop.toDp() }) }
}

/**
 * Floats [content] across the top of the screen, where the docked call bar sits, in a popup of the
 * current window (a menu): it stays above that window and goes away with it. Not focusable, so the
 * menu keeps the keyboard; touches on the bar reach the bar.
 */
@Composable
internal fun ScreenTopPopup(content: @Composable () -> Unit) {
    // Where popup coordinates start depends on the parent window (edge to edge or not, fitted to the
    // status bar or not) and the Android version, so the popup checks where it landed on screen and
    // moves by the difference once.
    var shift by remember { mutableStateOf(IntOffset.Zero) }
    val provider = remember(shift) {
        object : PopupPositionProvider {
            override fun calculatePosition(anchorBounds: IntRect, windowSize: IntSize, layoutDirection: LayoutDirection, popupContentSize: IntSize) = shift
        }
    }
    Popup(popupPositionProvider = provider, properties = PopupProperties(focusable = false, clippingEnabled = false)) {
        val popupView = LocalView.current
        Box(Modifier.width(LocalConfiguration.current.screenWidthDp.dp).onGloballyPositioned {
            val at = IntArray(2).also { popupView.getLocationOnScreen(it) }
            if (at[0] != 0 || at[1] != 0) shift = IntOffset(shift.x - at[0], shift.y - at[1])
        }) { content() }
    }
}

/**
 * The full Live view in the companion sheet: orb, big captions, provider, mute and end. [onCollapse]
 * (the chevron) goes back to the floating pill.
 */
@Composable
internal fun LivePanel(live: LiveVoice, name: String, onCollapse: (() -> Unit)? = null) {
    val ui by live.ui.collectAsState()
    val input by live.inputLevel.collectAsState()
    val output by live.outputLevel.collectAsState()
    Column(Modifier.fillMaxSize().padding(16.dp).testTag(LIVE_PANEL), horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(12.dp)) {
        if (onCollapse != null) Row(Modifier.fillMaxWidth()) {
            IconButton(onClick = onCollapse, modifier = Modifier.semantics { contentDescription = "Show the conversation" }) {
                Icon(painterResource(R.drawable.ic_expand_more), contentDescription = null, tint = VerdeColors.Muted)
            }
        }
        Text(when (ui.phase) {
            LivePhase.Connecting -> "Connecting…"
            LivePhase.Reconnecting -> "Reconnecting…"
            LivePhase.Live -> if (ui.muted) "Live · mic muted" else "Live with $name"
            LivePhase.Failed -> "Live voice stopped"
            LivePhase.Off -> "Live voice"
        }, style = MaterialTheme.typography.titleMedium, modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
        if (ui.provider.isNotEmpty()) Text("${providerLabel(ui.provider)} · ${ui.voice}", style = MaterialTheme.typography.bodySmall, color = VerdeColors.Muted)
        LiveOrb(input, output, active = ui.phase == LivePhase.Live, modifier = Modifier.size(if (onCollapse != null) 120.dp else 160.dp))
        // Big captions: what you and the companion are saying, newest at the bottom.
        val scroll = rememberScrollState()
        LaunchedEffect(ui.captions) { scroll.animateScrollTo(scroll.maxValue) }
        Column(Modifier.weight(1f).fillMaxWidth().verticalScroll(scroll), verticalArrangement = Arrangement.spacedBy(10.dp, Alignment.Bottom)) {
            ui.captions.forEach { caption ->
                Text(caption.text, Modifier.fillMaxWidth(), textAlign = if (caption.user) TextAlign.End else TextAlign.Start,
                    color = if (caption.user) VerdeColors.Muted else VerdeColors.Text,
                    style = if (caption.user) MaterialTheme.typography.bodyLarge else MaterialTheme.typography.titleLarge)
            }
        }
        ui.error?.let { Text(it, color = MaterialTheme.colorScheme.error, textAlign = TextAlign.Center) }
        Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            if (ui.phase == LivePhase.Failed) {
                OutlinedButton(onClick = live::dismissError) { Text("Close") }
                if (!ui.needsSettings) Button(onClick = live::start) { Text("Try again") }
            } else {
                OutlinedButton(onClick = live::toggleMute, enabled = ui.phase == LivePhase.Live,
                    modifier = Modifier.semantics { contentDescription = if (ui.muted) "Unmute microphone" else "Mute microphone" }) {
                    Text(if (ui.muted) "Unmute" else "Mute")
                }
                Button(onClick = live::stop, colors = ButtonDefaults.buttonColors(containerColor = MaterialTheme.colorScheme.error)) { Text("End") }
            }
        }
    }
}

/**
 * The floating call bar over the companion conversation (desktop and Grok style): the companion,
 * dots that rise with whoever is talking, then settings, captions, mute and a red end. Tapping the
 * companion or the dots opens the full view. Stateless so tests can drive it. [compactCaptions]
 * keeps the captions card at a steady two lines, for the docked call bar.
 */
@Composable
internal fun LivePill(ui: LiveUi, input: Float, output: Float, character: AvatarSpec, name: String, captionsShown: Boolean,
    onExpand: () -> Unit, onSettings: () -> Unit, onCaptions: () -> Unit, onMute: () -> Unit, onEnd: () -> Unit,
    modifier: Modifier = Modifier, compactCaptions: Boolean = false) {
    val speaking = ui.phase == LivePhase.Live && output > .04f
    val live = ui.phase == LivePhase.Live
    Column(modifier.widthIn(max = 420.dp).padding(horizontal = 12.dp), horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(6.dp)) {
        Row(Modifier.fillMaxWidth().shadow(8.dp, RoundedCornerShape(50)).background(VerdeColors.PanelAlt, RoundedCornerShape(50))
            .border(1.dp, VerdeColors.Border, RoundedCornerShape(50)).padding(6.dp).testTag(LIVE_PILL),
            verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            Row(Modifier.weight(1f).clickable(onClickLabel = "Open the full Live view", onClick = onExpand),
                verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                Box(Modifier.size(40.dp).background(VerdeColors.AccentWash, CircleShape)
                    .border(1.dp, if (speaking) VerdeColors.Accent else VerdeColors.Border, CircleShape), contentAlignment = Alignment.Center) {
                    CompanionAvatar(character, CompanionState.Idle, size = 30.dp, description = name)
                }
                // S9: connecting reads as connecting, not as a silent row of dots.
                if (ui.phase == LivePhase.Connecting || ui.phase == LivePhase.Reconnecting) Row(Modifier.weight(1f).height(40.dp)
                    .semantics(mergeDescendants = true) { liveRegion = LiveRegionMode.Polite },
                    verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 2.dp, color = VerdeColors.Accent)
                    Text(liveStatusLabel(ui, false, name), style = MaterialTheme.typography.labelLarge, color = VerdeColors.Muted, maxLines = 1)
                }
                else LiveDots(ui, if (speaking) output else if (ui.muted) 0f else input, speaking, Modifier.weight(1f).height(40.dp)
                    .semantics { liveRegion = LiveRegionMode.Polite; contentDescription = liveStatusLabel(ui, speaking, name) })
            }
            // S33: one connecting surface: until the call is live only Close is offered.
            if (live) {
                PillButton(R.drawable.ic_settings, "Voice settings", PillTone.Plain, onSettings)
                PillButton(R.drawable.ic_closed_caption, if (captionsShown) "Hide captions" else "Show captions",
                    if (captionsShown) PillTone.Selected else PillTone.Plain, onCaptions)
                PillButton(if (ui.muted) R.drawable.ic_mic_off else R.drawable.ic_mic, if (ui.muted) "Unmute microphone" else "Mute microphone",
                    if (ui.muted) PillTone.Warning else PillTone.Plain, onMute)
            }
            PillButton(R.drawable.ic_close, if (live) "End live voice" else "Cancel live voice", PillTone.Danger, onEnd)
        }
        if (captionsShown && live) LiveCaptionsCard(ui, name, compactCaptions,
            Modifier.fillMaxWidth().clickable(onClickLabel = "Open the full Live view", onClick = onExpand))
    }
}

/**
 * Live while the companion sheet is closed: the pill docked above every screen, which moves down to
 * make room, so it covers nothing and nothing in the app covers it until the call is ended. A
 * failed call shows its reason with Try again and Close instead. The levels are read here, not by
 * the caller, so only the bar redraws as they change (the mic updates them every 20 ms).
 */
@Composable
internal fun LiveCallBar(ui: LiveUi, input: () -> Float, output: () -> Float, character: AvatarSpec, name: String, captionsShown: Boolean,
    onExpand: () -> Unit, onSettings: () -> Unit, onCaptions: () -> Unit, onMute: () -> Unit, onEnd: () -> Unit,
    onRetry: () -> Unit, onClose: () -> Unit, modifier: Modifier = Modifier, statusBarHeight: Dp? = null) {
    // Floats: no backdrop, so only the pill and captions cover what's under them. The shell passes
    // the screen's top inset: in a dialog's window or a menu's popup the bar's own insets aren't the screen's.
    // Takes no space until a call is live (the host can be set up early, see A7-8).
    if (!ui.active) return
    val top = if (statusBarHeight != null) Modifier.padding(top = statusBarHeight)
        else Modifier.windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Top + WindowInsetsSides.Horizontal))
    Column(modifier.fillMaxWidth().then(top).testTag(LIVE_CALL_BAR)) {
        Box(Modifier.fillMaxWidth().padding(vertical = 6.dp), contentAlignment = Alignment.Center) {
            // A failed call explains itself in the companion sheet's card (S9), never in a second,
            // red banner over it (r5: it flashed above the needs-setup card for a frame).
            if (ui.active) LivePill(ui, input(), output(), character, name, captionsShown, onExpand, onSettings, onCaptions, onMute, onEnd,
                compactCaptions = true)
        }
    }
}

/**
 * Live's call bar floating over the top of the app: the shell draws it after every screen, the
 * drawer and the bubble, so it is above all of them without taking any of their space. It reports
 * where it ends on screen for [LiveOverMenu].
 */
@Composable
internal fun LiveShellBar(host: LiveBarHost, statusTop: Int) {
    DisposableEffect(host) { onDispose { host.height = 0; host.bottom = 0 } }
    Box(Modifier.fillMaxWidth().onGloballyPositioned {
        host.height = it.size.height
        host.bottom = (it.positionOnScreen().y + it.size.height).roundToInt()
    }) {
        host.Bar(with(LocalDensity.current) { statusTop.toDp() })
    }
}

internal fun liveStatusLabel(ui: LiveUi, speaking: Boolean, name: String): String = when (ui.phase) {
    LivePhase.Connecting -> "Connecting…"
    LivePhase.Reconnecting -> "Reconnecting…"
    LivePhase.Live -> if (ui.muted) "Muted" else if (speaking) "$name is speaking" else "Listening"
    LivePhase.Failed -> "Live voice stopped"
    LivePhase.Off -> "Live voice"
}

private enum class PillTone { Plain, Selected, Warning, Danger }

@Composable
private fun PillButton(icon: Int, label: String, tone: PillTone, onClick: () -> Unit, enabled: Boolean = true) {
    val (fill, ring, tint) = when (tone) {
        PillTone.Plain -> Triple(VerdeColors.Panel, VerdeColors.Border, VerdeColors.Muted)
        PillTone.Selected -> Triple(VerdeColors.AccentWash, VerdeColors.Accent, VerdeColors.Accent)
        PillTone.Warning -> Triple(VerdeColors.DangerPanel, VerdeColors.Danger, VerdeColors.Danger)
        PillTone.Danger -> Triple(VerdeColors.Danger, VerdeColors.Danger, Color.White)
    }
    Box(Modifier.size(40.dp).background(fill, CircleShape).border(1.dp, ring, CircleShape)
        .clickable(enabled = enabled, onClickLabel = label, onClick = onClick).semantics { contentDescription = label },
        contentAlignment = Alignment.Center) {
        Icon(painterResource(icon), contentDescription = null, tint = if (enabled) tint else tint.copy(alpha = .4f), modifier = Modifier.size(20.dp))
    }
}

/** A row of dots that rise into a wave with the loudness of whoever is talking; one travelling dot while connecting. */
@Composable
private fun LiveDots(ui: LiveUi, level: Float, speaking: Boolean, modifier: Modifier) {
    val transition = rememberInfiniteTransition(label = "Live dots")
    val phase by transition.animateFloat(0f, (2 * Math.PI).toFloat(), infiniteRepeatable(tween(1400, easing = LinearEasing), RepeatMode.Restart), label = "ripple")
    val connecting = ui.phase == LivePhase.Connecting || ui.phase == LivePhase.Reconnecting
    val tint = when {
        speaking -> VerdeColors.Accent
        ui.phase == LivePhase.Live && !ui.muted -> VerdeColors.Muted
        else -> VerdeColors.Subtle
    }
    val accent = VerdeColors.Accent
    val subtle = VerdeColors.Subtle
    val clamped = level.coerceIn(0f, 1f)
    Canvas(modifier) {
        val dot = 4.dp.toPx()
        val step = dot + 4.dp.toPx()
        val count = maxOf(((size.width + step - dot) / step).toInt(), 1)
        val span = count * step - (step - dot)
        val x0 = (size.width - span) / 2f
        val mid = size.height / 2f
        val travelling = ((phase / (2 * Math.PI)) * count).toInt().coerceIn(0, count - 1)
        for (i in 0 until count) {
            val t = if (count == 1) .5f else i / (count - 1f)
            val envelope = 1f - kotlin.math.abs(t - .5f) * 1.4f
            val ripple = .65f + .35f * kotlin.math.sin(i * 1.9f + phase)
            val h = if (connecting) dot else dot + clamped * envelope * ripple * size.height * .6f
            val color = if (connecting) (if (i == travelling) accent else subtle) else tint
            drawRoundRect(color, Offset(x0 + i * step, mid - h / 2f), Size(dot, h), CornerRadius(dot / 2f))
        }
    }
}

/**
 * Under the pill: the newest two spoken lines. [compact] gives each line one row and always takes two
 * rows, so the docked call bar (and the screen under it) doesn't jump as lines come and go.
 */
@Composable
private fun LiveCaptionsCard(ui: LiveUi, name: String, compact: Boolean, modifier: Modifier) {
    // Compact means floating over the app (the call bar): a shadow lifts it off what's under it.
    Column(modifier.then(if (compact) Modifier.shadow(6.dp, RoundedCornerShape(14.dp)) else Modifier)
        .background(VerdeColors.PanelAlt, RoundedCornerShape(14.dp)).border(1.dp, VerdeColors.Border, RoundedCornerShape(14.dp))
        .padding(horizontal = 14.dp, vertical = if (compact) 8.dp else 10.dp).testTag(LIVE_PILL_CAPTIONS), verticalArrangement = Arrangement.spacedBy(4.dp)) {
        val lines = ui.captions.takeLast(2)
        if (lines.isEmpty()) {
            Text(if (ui.phase == LivePhase.Live) (if (ui.muted) "Muted. Unmute to talk." else "Listening. Speak naturally.") else liveStatusLabel(ui, false, name),
                style = MaterialTheme.typography.bodySmall, color = VerdeColors.Subtle, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
        lines.forEach { caption ->
            Text("${if (caption.user) "You" else name}: ${caption.text}", style = MaterialTheme.typography.bodySmall,
                color = if (caption.user) VerdeColors.Muted else VerdeColors.Text, maxLines = if (compact) 1 else 2, overflow = TextOverflow.Ellipsis)
        }
        if (compact) repeat(2 - maxOf(lines.size, 1)) { Text("", style = MaterialTheme.typography.bodySmall) }
    }
}

/** A soft orb: its core follows the companion's voice, its ring the user's. */
@Composable
internal fun LiveOrb(input: Float, output: Float, active: Boolean, modifier: Modifier = Modifier) {
    val inner by animateFloatAsState(if (active) .55f + .35f * output else .5f, label = "Live orb voice")
    val ring by animateFloatAsState(if (active) .72f + .25f * input else .7f, label = "Live orb mic")
    val accent = VerdeColors.Accent
    val wash = VerdeColors.AccentWash
    Canvas(modifier.semantics { contentDescription = if (active) "Live conversation" else "Live voice idle" }) {
        val radius = size.minDimension / 2f
        val center = Offset(size.width / 2f, size.height / 2f)
        drawCircle(wash, radius * ring, center)
        drawCircle(accent.copy(alpha = .35f + .5f * input), radius * ring, center, style = Stroke(width = 3.dp.toPx()))
        drawCircle(accent.copy(alpha = .75f), radius * inner, center)
    }
}

internal fun providerLabel(id: String): String = when (id) {
    "xai" -> "xAI Grok"
    "openai" -> "OpenAI"
    "gemini" -> "Google Gemini"
    else -> id
}

/** Companion settings → Live voice: providers (keys stay on the desktop), voice, model and default. */
@Composable
internal fun LiveVoiceSettings(live: LiveVoice) {
    val view by live.voice.collectAsState()
    LaunchedEffect(live) { live.refreshProviders() }
    VerdeSection("Live voice")
    Text("Real-time conversation uses your own API key from xAI, OpenAI or Google. The key is sent to your desktop and stored only there; " +
        "this phone gets a short-lived token per conversation. ChatGPT, SuperGrok and Gemini subscriptions don't include API access.",
        Modifier.padding(horizontal = 16.dp), style = MaterialTheme.typography.bodySmall, color = VerdeColors.Muted)
    val current = view
    when {
        current == null || (!current.loaded && current.loading) -> LinearProgressIndicator(Modifier.fillMaxWidth().padding(16.dp))
        !current.supported -> Text("Update verde on the computer to use live voice.", Modifier.padding(16.dp))
        else -> current.providers.forEach { provider ->
            key(provider.id) { ProviderRow(live, provider, isDefault = current.default_provider == provider.id) }
        }
    }
}

@Composable
private fun ProviderRow(live: LiveVoice, provider: VoiceProvider, isDefault: Boolean) {
    var expanded by rememberSaveable { mutableStateOf(false) }
    var key by remember { mutableStateOf("") }
    var model by rememberSaveable(provider.model) { mutableStateOf(provider.model) }
    var busy by remember { mutableStateOf(false) }
    var message by remember { mutableStateOf<String?>(null) }
    fun save(apiKey: String?, voice: String? = null, makeDefault: Boolean? = null, newModel: String? = null) {
        busy = true; message = null
        live.configure(provider.id, apiKey, newModel, voice, makeDefault) { error ->
            busy = false
            message = error ?: "Saved on your desktop."
            if (error == null) key = ""
        }
    }
    Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 6.dp)
        .background(VerdeColors.PanelAlt, RoundedCornerShape(10.dp)).border(1.dp, VerdeColors.Border, RoundedCornerShape(10.dp))) {
        val title = provider.label.ifBlank { providerLabel(provider.id) } + if (isDefault) " · default" else ""
        val keyLine = when (provider.key_source) {
            "verde" -> "API key saved on your desktop"
            "environment" -> "API key from the desktop's environment"
            else -> "No API key"
        }
        // W: no state-less dot; the key line says the state, a chevron says it opens.
        Row(Modifier.fillMaxWidth().heightIn(min = 48.dp).clickable(role = androidx.compose.ui.semantics.Role.Button) { expanded = !expanded }
            .nameOnly("$title, $keyLine", state = if (expanded) "Expanded" else "Collapsed").padding(12.dp),
            verticalAlignment = Alignment.CenterVertically) {
            Column(Modifier.weight(1f)) {
                Text(title, style = MaterialTheme.typography.titleSmall)
                Text(keyLine, style = MaterialTheme.typography.bodySmall, color = if (provider.configured) VerdeColors.Accent else VerdeColors.Muted)
            }
            Chevron(expanded)
        }
        if (expanded) Column(Modifier.padding(start = 12.dp, end = 12.dp, bottom = 12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            OutlinedTextField(key, { key = it.trim() }, Modifier.fillMaxWidth(), enabled = !busy, singleLine = true,
                label = { Text(if (provider.configured) "Replace API key" else "Add API key") },
                visualTransformation = PasswordVisualTransformation(),
                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password, autoCorrectEnabled = false))
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Button(onClick = { save(key) }, enabled = !busy && key.isNotEmpty()) { Text("Save key") }
                if (provider.key_source == "verde") TextButton(onClick = { save("") }, enabled = !busy) { Text("Remove key") }
            }
            if (provider.voices.isNotEmpty()) {
                val choices = provider.voices.map { ChatChoice(it, it) }
                Picker("Voice", provider.voice.ifEmpty { "Default" }, choices, enabled = !busy) { save(null, voice = it) }
            }
            OutlinedTextField(model, { model = it.trim() }, Modifier.fillMaxWidth(), enabled = !busy, singleLine = true,
                label = { Text("Model (advanced)") })
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                if (model != provider.model && model.isNotEmpty()) TextButton(onClick = { save(null, newModel = model) }, enabled = !busy) { Text("Save model") }
                if (!isDefault) TextButton(onClick = { save(null, makeDefault = true) }, enabled = !busy && provider.configured) { Text("Make default") }
            }
            message?.let { Text(it, style = MaterialTheme.typography.bodySmall, color = VerdeColors.Muted) }
        }
    }
}

/** Header button that starts or ends Live. */
@Composable
internal fun LiveButton(active: Boolean, onClick: () -> Unit) {
    IconButton(onClick = onClick, modifier = Modifier.semantics { contentDescription = if (active) "End live voice" else "Start live voice" }) {
        Icon(painterResource(R.drawable.ic_waveform), contentDescription = null, tint = if (active) VerdeColors.Accent else VerdeColors.Text)
    }
}

internal enum class LiveButtonState { Ready, Connecting, Active, Offline, Unsupported, Switching }

/** Pure availability & phase mapping for the companion header's discoverable Live voice button. */
internal fun companionLiveButtonState(
    liveUi: LiveUi?,
    liveStarting: Boolean,
    liveSupported: Boolean,
    online: Boolean,
    isActive: Boolean,
): LiveButtonState = when {
    liveUi?.phase == LivePhase.Live || liveUi?.phase == LivePhase.Reconnecting -> LiveButtonState.Active
    liveStarting || liveUi?.phase == LivePhase.Connecting -> LiveButtonState.Connecting
    !liveSupported -> LiveButtonState.Unsupported
    !online -> LiveButtonState.Offline
    !isActive -> LiveButtonState.Switching
    else -> LiveButtonState.Ready
}

internal fun companionLiveButtonLabel(state: LiveButtonState): String = when (state) {
    LiveButtonState.Active -> "End live"
    LiveButtonState.Connecting -> "Connecting…"
    LiveButtonState.Ready, LiveButtonState.Offline, LiveButtonState.Unsupported, LiveButtonState.Switching -> "Live"
}

internal fun companionLiveButtonDescription(state: LiveButtonState, companionName: String, hostLabel: String?): String = when (state) {
    LiveButtonState.Ready -> "Start live voice chat with $companionName"
    LiveButtonState.Connecting -> "Cancel live voice chat with $companionName"
    LiveButtonState.Active -> "End live voice chat with $companionName"
    LiveButtonState.Offline -> "Live voice unavailable: ${hostLabel ?: "host"} is offline"
    LiveButtonState.Unsupported -> "Live voice unavailable: update verde on ${hostLabel ?: "this host"}"
    LiveButtonState.Switching -> "Live voice unavailable while opening $companionName"
}

/**
 * Discoverable two-way Live voice button in the companion header, visually and semantically
 * distinct from the composer's dictation microphone. Shows start, connecting, active/end, and
 * disabled unavailable (offline / unsupported) states on phone and Fold.
 */
@Composable
internal fun CompanionLiveButton(
    state: LiveButtonState,
    companionName: String,
    hostLabel: String?,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val enabled = state == LiveButtonState.Ready || state == LiveButtonState.Connecting || state == LiveButtonState.Active
    val active = state == LiveButtonState.Active || state == LiveButtonState.Connecting
    val label = companionLiveButtonLabel(state)
    val description = companionLiveButtonDescription(state, companionName, hostLabel)
    val bg = when {
        state == LiveButtonState.Active -> VerdeColors.Accent
        state == LiveButtonState.Connecting -> VerdeColors.Accent.copy(alpha = 0.18f)
        enabled -> VerdeColors.PanelAlt
        else -> VerdeColors.PanelAlt.copy(alpha = 0.45f)
    }
    val borderColor = when {
        active -> VerdeColors.Accent
        enabled -> VerdeColors.Border
        else -> VerdeColors.Border.copy(alpha = 0.45f)
    }
    val contentColor = when {
        state == LiveButtonState.Active -> VerdeColors.Background
        state == LiveButtonState.Connecting -> VerdeColors.Accent
        enabled -> VerdeColors.Text
        else -> VerdeColors.Muted
    }
    val iconTint = when {
        state == LiveButtonState.Active -> VerdeColors.Background
        enabled -> VerdeColors.Accent
        else -> VerdeColors.Muted
    }
    Box(
        modifier = modifier
            .minimumInteractiveComponentSize()
            .testTag(COMPANION_LIVE_BUTTON)
            .background(bg, CircleShape)
            .border(1.dp, borderColor, CircleShape)
            .then(if (enabled) Modifier.clickable(role = androidx.compose.ui.semantics.Role.Button, onClick = onClick)
                .pointerHoverIcon(PointerIcon.Hand) else Modifier)
            .semantics(mergeDescendants = true) {
                contentDescription = description
                if (!enabled) this.disabled()
            }
            .padding(horizontal = 12.dp, vertical = 7.dp),
        contentAlignment = Alignment.Center,
    ) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(5.dp)) {
            Icon(painterResource(R.drawable.ic_waveform), contentDescription = null, tint = iconTint, modifier = Modifier.size(16.dp))
            Text(label, style = MaterialTheme.typography.labelMedium, color = contentColor, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
    }
}

internal const val LIVE_FAILURE = "live-failure"

/**
 * S9: a failed call inside the companion sheet: its reason, then the repair. A missing or rejected
 * key opens Companion settings; anything else can be tried again. It goes away with the sheet.
 */
@Composable
internal fun LiveFailureCard(ui: LiveUi, onSettings: () -> Unit, onRetry: () -> Unit, onClose: () -> Unit) {
    // S33: one card on both platforms: amber for a key to add or replace ("needs setup"), red only
    // for a real failure; the title, the shared copy, then [Not now] [Open Companion settings | Try again].
    val setup = ui.needsSettings
    val edge = if (setup) VerdeColors.Warning else VerdeColors.Danger
    val shape = RoundedCornerShape(12.dp)
    Column(Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 6.dp)
        .background(VerdeColors.PanelAlt, shape).border(1.dp, edge.copy(alpha = .6f), shape)
        .padding(start = 12.dp, end = 8.dp, top = 10.dp, bottom = 6.dp).testTag(LIVE_FAILURE),
        verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Icon(Icons.Filled.Warning, contentDescription = null, tint = edge, modifier = Modifier.size(18.dp))
            Text(if (setup) "Live voice needs setup" else "Live voice stopped", style = MaterialTheme.typography.titleSmall,
                color = VerdeColors.Text, modifier = Modifier.semantics { heading() })
        }
        Text(ui.error ?: liveError(ui.errorCode), Modifier.semantics { liveRegion = LiveRegionMode.Polite },
            style = MaterialTheme.typography.bodyMedium, color = VerdeColors.Text)
        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.End), verticalAlignment = Alignment.CenterVertically) {
            // S46: the same pair as iOS: tonal "Not now" and the filled primary action, one height.
            val colors = MaterialTheme.colorScheme
            NamedButton("Not now", onClose, Modifier.heightIn(min = 44.dp), container = VerdeColors.AccentWash, content = colors.primary,
                shape = MaterialTheme.shapes.small, padding = PaddingValues(horizontal = 16.dp))
            NamedButton(if (setup) "Open Companion settings" else "Try again", if (setup) onSettings else onRetry, Modifier.heightIn(min = 44.dp),
                container = colors.primary, content = colors.onPrimary, shape = MaterialTheme.shapes.small,
                padding = PaddingValues(horizontal = 16.dp))
        }
    }
}

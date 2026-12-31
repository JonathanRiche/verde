package dev.verdeai.app

import android.Manifest
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowRight
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.key.*
import androidx.compose.ui.input.pointer.PointerIcon
import androidx.compose.ui.input.pointer.pointerHoverIcon
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import dev.verdeai.core.SignInBrowser
import dev.verdeai.core.SignInRequest
import dev.verdeai.core.SignInView
import kotlinx.coroutines.delay

/** What an approved browser may do. The wire values and names are the desktop's. */
internal enum class SignInPreset(val wire: String, val label: String, val detail: String) {
    Full("full", "Full", "Chats, terminals, files and running tasks."),
    Chat("chat", "Chat", "Chat, with your approval for changes. Look at terminals and files."),
    Monitor("monitor", "Monitor", "Look only. It can't change anything.");

    companion object { fun label(wire: String?) = entries.find { it.wire == wire }?.label ?: "Custom" }
}

/** "Sam (sam@example.com)", or the login alone. */
internal fun signInPerson(request: SignInRequest): String =
    request.requester_name?.trim()?.takeIf { it.isNotEmpty() && it != request.requester_login }
        ?.let { "$it (${request.requester_login})" } ?: request.requester_login

/** "2:05" left. */
internal fun signInTimeLeft(expiresAtMs: Long, nowMs: Long): String {
    val seconds = ((expiresAtMs - nowMs).coerceAtLeast(0) + 999) / 1000
    return "%d:%02d".format(java.util.Locale.ROOT, seconds / 60, seconds % 60)
}

/** Read out letter by letter: "7, K, Q, 4". */
internal fun spokenCode(code: String): String = code.toList().joinToString(", ")

/** How long Allow and Deny wait after a request appears. */
internal const val SIGN_IN_ARM_MS = 600L
internal const val SIGN_IN_SHEET = "sign-in-sheet"

/**
 * The sheet over everything while a browser waits, and what keeps its notifications in step. Held
 * back while the app lock covers Verde: nothing can be answered there.
 */
@Composable
internal fun SignInPrompts(model: SignInModel, hosts: HostsState) {
    val state by model.state.collectAsState()
    val locked = LocalAppLocked.current
    val lifecycle by LocalLifecycleOwner.current.lifecycle.currentStateFlow.collectAsState()
    val visible = lifecycle.isAtLeast(Lifecycle.State.RESUMED) && !locked
    val context = LocalContext.current
    val listed = if (!visible) emptySet() else state.hosts.flatMap { (id, query) ->
        query.data?.takeIf { it.state == "ready" }?.requests.orEmpty().map { NotificationTags.signIn(id, it.request_id) }
    }.toSet()
    LaunchedEffect(listed) {
        VisibleSignIns.tags = listed
        if (listed.isNotEmpty()) PushNotifier(context.applicationContext).let { notifier ->
            listed.forEach { notifier.cancel(it, NotificationTags.PUSH_ID) }
        }
    }
    DisposableEffect(Unit) { onDispose { VisibleSignIns.tags = emptySet() } }
    val prompt = state.prompt ?: return
    if (locked) return
    LaunchedEffect(prompt.hostId, prompt.requestId, visible) { if (visible) model.seen() }
    // Another request starts over: no choice, focus or half-made tap carries over to it.
    key(prompt.hostId, prompt.requestId) {
        SignInSheet(prompt, status = hosts.rows.find { it.saved.id == prompt.hostId }?.takeIf { it.view?.connection_notice == true }?.let(::hostStatus),
            onAnswer = model::answer, onRetry = model::retry, onDismiss = model::dismiss)
    }
}

/** One browser's request: who and what asks, the code to compare, and Allow or Deny. Closing it answers nothing. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun SignInSheet(prompt: SignInPrompt, status: String? = null, onAnswer: (String, Boolean, Boolean, String) -> Unit,
    onRetry: () -> Unit, onDismiss: () -> Unit) {
    val now = rememberNow(prompt.phase == SignInPhase.Ask)
    val request = prompt.request
    val phase = if (prompt.phase == SignInPhase.Ask && !prompt.sending && (request == null || now >= request.expires_at_ms)) SignInPhase.Gone else prompt.phase
    var preset by rememberSaveable { mutableStateOf(SignInPreset.Full) }
    var keep by rememberSaveable { mutableStateOf(true) }
    var armed by remember { mutableStateOf(false) }
    // The sheet can come up by itself: a tap meant for what was under it must not answer.
    LaunchedEffect(phase == SignInPhase.Ask) { armed = false; if (phase == SignInPhase.Ask) { delay(SIGN_IN_ARM_MS); armed = true } }
    val hand = Modifier.pointerHoverIcon(PointerIcon.Hand)
    ModalBottomSheet(onDismissRequest = onDismiss, dragHandle = { TopModalDragHandle() }, containerColor = VerdeColors.Panel,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
        LiveOverModal()
        KeyboardFocusRing(VerdeColors.Accent) {
            Column(Modifier.fillMaxWidth().testTag(SIGN_IN_SHEET).onPreviewKeyEvent {
                if (it.key == Key.Escape && it.type == KeyEventType.KeyDown) { onDismiss(); true } else false
            }.padding(horizontal = 20.dp).padding(bottom = 16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text(if (prompt.computer.isBlank()) "Browser sign-in" else "Sign in to Verde on ${prompt.computer}?",
                        Modifier.weight(1f).semantics { heading() }, style = MaterialTheme.typography.titleLarge)
                    SheetCloseButton(onDismiss)
                }
                // The buttons stay in reach below it, whatever the text size.
                Column(Modifier.weight(1f, fill = false).verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                    if (phase == SignInPhase.Ask && request != null) {
                        SignInDetails(prompt.computer, request, now)
                        SignInChoices(request, preset, keep, enabled = !prompt.sending, onPreset = { preset = it }, onKeep = { keep = it })
                        prompt.error?.let { SignInMessage(it, VerdeColors.Danger) }
                    } else if (phase == SignInPhase.Loading) {
                        Row(Modifier.heightIn(min = 48.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                            CircularProgressIndicator(Modifier.size(24.dp))
                            Text(status ?: "Loading the sign-in…", color = VerdeColors.Muted)
                        }
                    } else SignInMessage(signInMessage(phase, prompt))
                }
                if (phase == SignInPhase.Ask && request != null) Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(12.dp),
                    verticalAlignment = Alignment.CenterVertically) {
                    val enabled = armed && !prompt.sending
                    OutlinedButton(onClick = { onAnswer(request.request_id, false, false, preset.wire) }, enabled = enabled, shape = MaterialTheme.shapes.small,
                        modifier = hand.weight(1f).heightIn(min = 48.dp)) { Text("Deny") }
                    Button(onClick = { onAnswer(request.request_id, true, request.remember && keep, preset.wire) }, enabled = enabled, shape = MaterialTheme.shapes.small,
                        modifier = hand.weight(1f).heightIn(min = 48.dp)) {
                        if (prompt.sending) CircularProgressIndicator(Modifier.size(20.dp).semantics { contentDescription = "Sending your answer" }, strokeWidth = 2.dp)
                        else Text("Allow")
                    }
                } else if (phase == SignInPhase.Failed) Button(onClick = onRetry, shape = MaterialTheme.shapes.small,
                    modifier = hand.fillMaxWidth().heightIn(min = 48.dp)) { Text("Try again") }
                else if (phase != SignInPhase.Loading) Button(onClick = onDismiss, shape = MaterialTheme.shapes.small,
                    modifier = hand.fillMaxWidth().heightIn(min = 48.dp)) { Text("Done") }
            }
        }
    }
}

internal fun signInMessage(phase: SignInPhase, prompt: SignInPrompt): String = when (phase) {
    SignInPhase.Allowed -> "Allowed. Go back to the browser to continue."
    SignInPhase.Denied -> "Denied. The browser was not let in."
    SignInPhase.Gone -> "This sign-in was already answered or has expired. Start again in the browser if you still need it."
    SignInPhase.Refused -> "This phone can't let browsers in to this computer."
    SignInPhase.Outdated -> "Update Verde on this computer to sign in browsers from your phone."
    SignInPhase.Failed -> prompt.error ?: "Couldn't load the sign-in."
    SignInPhase.BadLink -> "This isn't a working sign-in link. Scan the code in the browser again."
    SignInPhase.NotPaired -> "This phone isn't paired with that computer. Pair it first, or use a device that is."
    SignInPhase.Loading, SignInPhase.Ask -> ""
}

@Composable
private fun SignInMessage(text: String, color: androidx.compose.ui.graphics.Color = MaterialTheme.colorScheme.onSurface) {
    SelectionContainer(Modifier.pointerHoverIcon(PointerIcon.Text)) {
        Text(text, Modifier.semantics { liveRegion = LiveRegionMode.Polite }, color = color)
    }
}

@Composable
private fun SignInDetails(computer: String, request: SignInRequest, now: Long) {
    SelectionContainer(Modifier.pointerHoverIcon(PointerIcon.Text)) {
        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            SignInDetail("Browser", request.browser)
            if (computer.isNotBlank()) SignInDetail("Computer", computer)
            SignInDetail("Asked by", signInPerson(request))
            SignInDetail("Address", request.requester_address)
        }
    }
    Column(Modifier.fillMaxWidth().background(VerdeColors.Background, MaterialTheme.shapes.small).padding(16.dp),
        horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Text(request.match_code, Modifier.clearAndSetSemantics { contentDescription = "Code ${spokenCode(request.match_code)}" },
            fontFamily = VerdeMono, fontWeight = FontWeight.SemiBold, fontSize = 40.sp, lineHeight = 48.sp, letterSpacing = 6.sp, maxLines = 1)
        Text("Allow it only if the browser shows this code.", textAlign = TextAlign.Center)
        Text("Expires in ${signInTimeLeft(request.expires_at_ms, now)}", style = MaterialTheme.typography.bodySmall, color = VerdeColors.Muted)
    }
}

@Composable
private fun SignInDetail(label: String, value: String) {
    Column(Modifier.fillMaxWidth().semantics(mergeDescendants = true) { }) {
        Text(label, style = MaterialTheme.typography.bodySmall, color = VerdeColors.Muted)
        Text(value, style = MaterialTheme.typography.bodyLarge)
    }
}

@Composable
private fun SignInChoices(request: SignInRequest, preset: SignInPreset, keep: Boolean, enabled: Boolean,
    onPreset: (SignInPreset) -> Unit, onKeep: (Boolean) -> Unit) {
    val hand = Modifier.pointerHoverIcon(PointerIcon.Hand)
    Text("Permissions", Modifier.semantics { heading() }, style = SectionHeaderStyle, color = MaterialTheme.colorScheme.onSurfaceVariant)
    Column(Modifier.selectableGroup()) {
        SignInPreset.entries.forEach { option ->
            Row(hand.fillMaxWidth().selectable(selected = preset == option, enabled = enabled, role = Role.RadioButton) { onPreset(option) }
                .nameOnly("${option.label}, ${option.detail}").heightIn(min = 48.dp).padding(vertical = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                RadioButton(selected = preset == option, onClick = null, enabled = enabled)
                Column(Modifier.padding(start = 16.dp)) {
                    Text(option.label, style = MaterialTheme.typography.bodyLarge)
                    Text(option.detail, style = MaterialTheme.typography.bodySmall, color = VerdeColors.Muted)
                }
            }
        }
    }
    // Only a browser that asked for it can be kept signed in.
    if (request.remember) Row(hand.fillMaxWidth().toggleable(keep, enabled = enabled, role = Role.Switch, onValueChange = onKeep)
        .nameOnly("Keep it signed in for 30 days, when off, 8 hours").heightIn(min = 48.dp).padding(vertical = 8.dp),
        verticalAlignment = Alignment.CenterVertically) {
        Column(Modifier.weight(1f).padding(end = 16.dp)) {
            Text("Keep it signed in for 30 days", style = MaterialTheme.typography.bodyLarge)
            Text("When off, 8 hours.", style = MaterialTheme.typography.bodySmall, color = VerdeColors.Muted)
        }
        Switch(checked = keep, onCheckedChange = null, enabled = enabled)
    } else Text("It stays signed in for 8 hours.", style = MaterialTheme.typography.bodySmall, color = VerdeColors.Muted)
}

/** "1 browser waiting", "2 browsers signed in" or "No browsers signed in", for the computer's row. */
internal fun signInSummary(view: SignInView): String {
    fun browsers(n: Int) = "$n browser${if (n == 1) "" else "s"}"
    return when {
        view.requests.isNotEmpty() -> "${browsers(view.requests.size)} waiting"
        view.browsers.isNotEmpty() -> "${browsers(view.browsers.size)} signed in"
        else -> "No browsers signed in"
    }
}

/** A computer's way into [BrowserSignInScreen], under its row in Devices. */
@Composable
internal fun BrowserSignInLink(computer: String, view: SignInView, onOpen: () -> Unit) {
    val detail = signInSummary(view)
    Row(Modifier.fillMaxWidth().heightIn(min = 48.dp).pointerHoverIcon(PointerIcon.Hand).clickable(role = Role.Button, onClick = onOpen)
        .nameOnly("Browser sign-in on $computer, $detail").padding(vertical = 8.dp), verticalAlignment = Alignment.CenterVertically) {
        Column(Modifier.weight(1f).padding(end = 16.dp)) {
            Text("Browser sign-in", style = MaterialTheme.typography.bodyLarge)
            Text(detail, style = MaterialTheme.typography.bodySmall,
                color = if (view.requests.isNotEmpty()) MaterialTheme.colorScheme.primary else VerdeColors.Muted)
        }
        Icon(Icons.AutoMirrored.Filled.KeyboardArrowRight, contentDescription = null, tint = VerdeColors.Muted)
    }
}

/** Permissions, last used and end of access, one line each. */
internal fun browserLines(browser: SignInBrowser, nowMs: Long): List<String> = listOf(
    "Permissions: ${SignInPreset.label(browser.preset)}",
    browser.last_used_at_ms?.let { "Last used ${agoLabel(it, nowMs)}" } ?: "Not used yet",
    "Access ends ${routineTimeLabel(browser.expires_at_ms, nowMs)}",
)

/** Devices → a computer → Browser sign-in: who waits, and who is signed in. */
@Composable
internal fun BrowserSignInScreen(computer: String, view: SignInView?, notice: String?, onRequest: (String) -> Unit, onRemove: (String) -> Unit,
    onLink: (String) -> Unit, onRetry: () -> Unit, onBack: () -> Unit) {
    val now = rememberNow(true, if (view?.requests.isNullOrEmpty()) 30_000 else 1_000)
    var removing by rememberSaveable { mutableStateOf<String?>(null) }
    var scanning by remember { mutableStateOf(false) }
    var cameraNotice by remember { mutableStateOf<String?>(null) }
    val permission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        scanning = granted
        cameraNotice = if (granted) null else "Camera access is off. Allow it in Android's settings, or scan the code with the Camera app."
    }
    val hand = Modifier.pointerHoverIcon(PointerIcon.Hand)
    Column(Modifier.fillMaxSize()) {
        VerdeTopBar(title = { Text("Browser sign-in") }, showWorkspaceMenu = false, navigationIcon = {
            IconButton(onClick = onBack, modifier = Modifier.named("Back")) { Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = null) }
        })
        CompositionLocalProvider(LocalSectionInset provides 0.dp) {
        Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(computer, style = MaterialTheme.typography.titleMedium)
            when {
                view == null || !view.available && view.state == "loading" ->
                    CircularProgressIndicator(Modifier.size(24.dp).semantics { contentDescription = "Loading" })
                !view.available -> SignInMessage(signInMessage(if (view.state == "unsupported") SignInPhase.Outdated else SignInPhase.Refused, SignInPrompt()))
                else -> {
                    if (view.state == "failed") {
                        SignInMessage(view.error?.message ?: "Couldn't load browser sign-ins.", VerdeColors.Danger)
                        TextButton(onClick = onRetry, modifier = hand) { Text("Try again") }
                    }
                    VerdeSection("Waiting")
                    if (view.requests.isEmpty()) Text("No browser is waiting.", color = VerdeColors.Muted)
                    view.requests.forEach { request -> WaitingRow(request, now) { onRequest(request.request_id) } }
                    NamedButton("Scan QR code", { cameraNotice = null; permission.launch(Manifest.permission.CAMERA) }, hand.fillMaxWidth().heightIn(min = 48.dp),
                        container = MaterialTheme.colorScheme.secondaryContainer, content = MaterialTheme.colorScheme.onSecondaryContainer,
                        shape = MaterialTheme.shapes.small)
                    cameraNotice?.let { SignInMessage(it, VerdeColors.Danger) }
                    VerdeSection("Signed-in browsers")
                    notice?.let { SignInMessage(it, VerdeColors.Danger) }
                    if (view.browsers.isEmpty()) Text("No browsers signed in.", color = VerdeColors.Muted)
                    view.browsers.forEach { browser ->
                        BrowserRow(browser, now, busy = browser.device_id in view.busy_ids) { removing = browser.device_id }
                    }
                }
            }
            if (LocalBubbleReserve.current > 0.dp) Spacer(Modifier.height(BOTTOM_BAND))
        }
        }
    }
    if (LocalAppLocked.current) return
    removing?.let { id ->
        val browser = view?.browsers?.find { it.device_id == id }
        if (browser == null) LaunchedEffect(id) { removing = null }
        else AlertDialog(onDismissRequest = { removing = null }, title = { LiveOverModal(); Text("Remove ${browser.label}?") },
            text = { Text("It is signed out of $computer right away and has to ask again to come back.") },
            confirmButton = { TextButton(onClick = { removing = null; onRemove(id) }, modifier = hand) { Text("Remove", color = VerdeColors.Danger) } },
            dismissButton = { TextButton(onClick = { removing = null }, modifier = hand) { Text("Cancel") } })
    }
    if (scanning) QrScanner(onLink = { scanning = false; onLink(it) }, onClose = { scanning = false },
        onError = { scanning = false; cameraNotice = "The camera isn't available. Scan the code with the Camera app instead." },
        prompt = "Scan the code in the browser")
}

@Composable
private fun WaitingRow(request: SignInRequest, now: Long, onOpen: () -> Unit) {
    val left = "Expires in ${signInTimeLeft(request.expires_at_ms, now)}"
    Row(Modifier.fillMaxWidth().heightIn(min = 56.dp).pointerHoverIcon(PointerIcon.Hand).clickable(role = Role.Button, onClickLabel = "Review", onClick = onOpen)
        .nameOnly("${request.browser}, ${signInPerson(request)}, code ${spokenCode(request.match_code)}").padding(vertical = 8.dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
        Column(Modifier.weight(1f)) {
            Text(request.browser, style = MaterialTheme.typography.bodyLarge)
            Text(signInPerson(request), style = MaterialTheme.typography.bodySmall, color = VerdeColors.Muted)
            Text(left, style = MaterialTheme.typography.bodySmall, color = VerdeColors.Muted)
        }
        Text(request.match_code, fontFamily = VerdeMono, fontWeight = FontWeight.SemiBold, fontSize = 20.sp, letterSpacing = 2.sp, maxLines = 1)
        Icon(Icons.AutoMirrored.Filled.KeyboardArrowRight, contentDescription = null, tint = VerdeColors.Muted)
    }
}

@Composable
private fun BrowserRow(browser: SignInBrowser, now: Long, busy: Boolean, onRemove: () -> Unit) {
    Row(Modifier.fillMaxWidth().heightIn(min = 56.dp).padding(vertical = 8.dp), verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp)) {
        SelectionContainer(Modifier.weight(1f).pointerHoverIcon(PointerIcon.Text)) {
            Column(Modifier.semantics(mergeDescendants = true) { }) {
                Text(browser.label, style = MaterialTheme.typography.bodyLarge)
                browserLines(browser, now).forEach { Text(it, style = MaterialTheme.typography.bodySmall, color = VerdeColors.Muted) }
            }
        }
        if (busy) CircularProgressIndicator(Modifier.size(24.dp).semantics { contentDescription = "Removing ${browser.label}" })
        else TextButton(onClick = onRemove, modifier = Modifier.pointerHoverIcon(PointerIcon.Hand).heightIn(min = 48.dp)
            .semantics { contentDescription = "Remove ${browser.label}" }) { Text("Remove", color = VerdeColors.Danger) }
    }
}

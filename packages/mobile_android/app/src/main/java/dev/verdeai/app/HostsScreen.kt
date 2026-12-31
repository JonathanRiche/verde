package dev.verdeai.app

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material.icons.filled.Edit
import androidx.compose.material.icons.filled.Add
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.Role
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowRight
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.Check
import androidx.compose.foundation.clickable
import androidx.compose.material.icons.filled.Settings
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.unit.dp

/**
 * Host catalog, pairing and sign-out, shown to users as Devices. `onUse` returns to the chat list
 * after selecting a paired host; with [onBack] it is a screen of its own with a ‹ Back.
 */
@Composable
internal fun HostsScreen(model: HostsModel, onUse: () -> Unit = {}, onSecurity: (() -> Unit)? = null, onBack: (() -> Unit)? = null,
    signIns: SignInState = SignInState(), onBrowserSignIn: (String) -> Unit = {}) {
    val state by model.state.collectAsState()
    var adding by rememberSaveable { mutableStateOf(false) }
    var confirmation by remember { mutableStateOf<Pair<String, Boolean>?>(null) }
    var forgetting by remember { mutableStateOf<String?>(null) }
    var renaming by rememberSaveable { mutableStateOf<String?>(null) }
    var renameLabel by rememberSaveable { mutableStateOf("") }
    val pair = state.pairing?.let(model::pairing)
    BackHandler(enabled=pair != null) { model.showPairing(null) }
    Surface(Modifier.fillMaxSize()) { Column(Modifier.fillMaxSize()) {
        if (onBack != null && pair == null) VerdeTopBar(title = { Text("Devices") }, showWorkspaceMenu = false, navigationIcon = {
            IconButton(onClick = onBack, modifier = Modifier.named("Back")) {
                Icon(androidx.compose.material.icons.Icons.AutoMirrored.Filled.ArrowBack, contentDescription = null)
            }
        })
        if (pair != null) {
            Column(Modifier.safeDrawingPadding()) {
                TextButton(onClick={ model.showPairing(null) }) { Text("Back to devices") }
                Box(Modifier.weight(1f)) { PairingScreen(pair, onSignInLink={ model.showSignIn(SignInOpen(link=it)) }) }
            }
        } else Column(Modifier.safeDrawingPadding().verticalScroll(rememberScrollState()).padding(16.dp),
            verticalArrangement=Arrangement.spacedBy(16.dp)) {
            // Android-only (r5): no tagline, like iOS. "Host" stays in code and protocol.
            if (onBack == null) Text("Devices", style=MaterialTheme.typography.titleLarge)
            if (state.busy && !state.loading) LinearProgressIndicator(Modifier.fillMaxWidth())
            state.error?.let { Text(it, color=MaterialTheme.colorScheme.error) }
            when {
                state.loading -> {
                    if (state.busy) CircularProgressIndicator()
                    else Button(shape = MaterialTheme.shapes.small, onClick=model::load) { Text("Retry loading hosts") }
                }
                else -> {
                    if (state.rows.isEmpty()) Text("No saved hosts. Add a host to pair with verde.")
                    state.rows.forEach { row ->
                        val id = row.saved.id
                        val pending = row.busy || row.operation?.state == "pending"
                        val failure = row.operation?.error ?: row.view?.error
                        // S22: each host is a list row (name, status, chevron; actions in its ⋮ menu), as on
                        // iOS. Tapping an unselected paired host uses it; the selected one just says so.
                        val selected = state.active == id
                        val usable = row.view?.auth_state == "paired" && row.view.trust_proposal == null
                        val ownership = HostOwnership.normalize(row.saved.ownership)
                        val isGuest = ownership == HostOwnership.GUEST
                        val isUnconfirmed = ownership == HostOwnership.UNCONFIRMED
                        val links = state.peerLinks[id].orEmpty()
                        Column(Modifier.fillMaxWidth()) {
                            HostHeading(row, selected=selected, enabled=!state.busy,
                                onOpen=when {
                                    pending || row.fatal || state.busy -> null
                                    usable && !selected -> { { model.select(id, onUse) } }
                                    !usable && row.view?.auth_state != "signing_out" && row.view?.auth_state != "signed_out" -> { { model.showPairing(id) } }
                                    else -> null
                                },
                                onRename={ renameLabel=row.saved.label; renaming=id },
                                onMarkOwned=if (ownership != HostOwnership.OWNED) { { model.setOwnership(id, HostOwnership.OWNED) } } else null,
                                onMarkGuest=if (ownership != HostOwnership.GUEST) { { model.setOwnership(id, HostOwnership.GUEST) } } else null,
                                onSignOut=if (row.view != null && row.view.auth_state !in listOf("loading", "signed_out", "signing_out") && !pending && !row.fatal)
                                    { { confirmation=id to false } } else null,
                                onForget=if (canForgetHost(row)) { { forgetting=id } } else null)
                            Column(Modifier.padding(start=56.dp), verticalArrangement=Arrangement.spacedBy(4.dp)) {
                                if (usable && isUnconfirmed) {
                                    Text("Confirm whether this is your computer before auto-linking",
                                        style=MaterialTheme.typography.bodySmall, color=VerdeColors.Muted)
                                    Row(horizontalArrangement=Arrangement.spacedBy(8.dp)) {
                                        TextButton(
                                            onClick={ model.setOwnership(id, HostOwnership.OWNED) },
                                            enabled=!state.busy && !pending,
                                            contentPadding=PaddingValues(horizontal=8.dp, vertical=0.dp),
                                        ) { Text("My computer", style=MaterialTheme.typography.labelMedium) }
                                        TextButton(
                                            onClick={ model.setOwnership(id, HostOwnership.GUEST) },
                                            enabled=!state.busy && !pending,
                                            contentPadding=PaddingValues(horizontal=8.dp, vertical=0.dp),
                                        ) { Text("Shared / guest", style=MaterialTheme.typography.labelMedium) }
                                    }
                                } else if (usable && isGuest) {
                                    Text("Shared device · Not auto-linked",
                                        style=MaterialTheme.typography.bodySmall, color=VerdeColors.Muted)
                                } else if (usable && links.isNotEmpty()) {
                                    links.forEach { link ->
                                        Row(verticalAlignment=Alignment.CenterVertically,
                                            horizontalArrangement=Arrangement.spacedBy(8.dp)) {
                                            Text(link.detail,
                                                style=MaterialTheme.typography.bodySmall,
                                                color=if (link.state == PeerIntroCoordinator.STATE_REVOKED) VerdeColors.Danger else VerdeColors.Muted,
                                                modifier=Modifier.weight(1f, fill=false))
                                            if (link.canReconnect) {
                                                TextButton(
                                                    onClick={ model.reconnectPeer(id, link.targetRuntimeId ?: link.targetHostId) },
                                                    contentPadding=PaddingValues(horizontal=8.dp, vertical=0.dp),
                                                ) { Text("Reconnect", style=MaterialTheme.typography.labelMedium) }
                                            }
                                        }
                                    }
                                }
                                if (usable) signIns.view(id)?.takeIf { it.available }?.let { view ->
                                    BrowserSignInLink(row.saved.label, view) { onBrowserSignIn(id) }
                                }
                                when {
                                    failure?.code == "sign_out_unconfirmed" -> {
                                        Text("Sign out could not be confirmed. Your local pairing is still saved.")
                                        Text("If you remove it anyway, this device may remain listed on the desktop. Revoke it there when you can.")
                                        TextButton(onClick={ model.signOut(id) }, enabled=!state.busy && !pending) { Text("Retry sign out") }
                                        TextButton(onClick={ confirmation=id to true }, enabled=!state.busy && !pending) { Text("Remove from this phone anyway") }
                                    }
                                    failure?.code == "sign_out_delete_failed" -> {
                                        Text("Local data could not be removed. Unlock your phone and retry.")
                                        TextButton(onClick={ model.retry(id) }, enabled=!state.busy && !pending) { Text("Retry removal") }
                                    }
                                    row.view?.auth_state == "signed_out" -> {
                                        Text("Local credential and host trust have been removed.")
                                        TextButton(onClick={ model.remove(id) }) { Text("Remove from hosts") }
                                        TextButton(onClick={ model.showPairing(id) }) { Text("Pair again") }
                                    }
                                    row.fatal -> TextButton(onClick={ model.retry(id) }, enabled=!state.busy && !pending) { Text("Retry connection") }
                                    failure?.retryable == true -> TextButton(onClick={ model.retry(id) }, enabled=!state.busy && !pending) { Text("Retry connection") }
                                }
                                if (pending) { LinearProgressIndicator(Modifier.fillMaxWidth()); Text("Finishing host action…") }
                            }
                            HorizontalDivider(color=VerdeColors.Border)
                        }
                    }
                    // r5: the same full-width tonal "Add host" as iOS.
                    val colors = MaterialTheme.colorScheme
                    NamedButton("Add host", { adding=true }, Modifier.fillMaxWidth().heightIn(min=48.dp), enabled=!state.busy,
                        container=colors.secondaryContainer, content=colors.onSecondaryContainer, shape=MaterialTheme.shapes.small) {
                        Icon(Icons.Filled.Add, contentDescription=null, modifier=Modifier.size(18.dp))
                        Spacer(Modifier.width(6.dp))
                        Text("Add host")
                    }
                }
            }
            // Settings is a drawer tab; Hosts doesn't repeat it (iOS parity).
            // Clear of the bottom band that holds the resting companion bubble (r5).
            if (LocalBubbleReserve.current > 0.dp) Spacer(Modifier.height(BOTTOM_BAND))
        }
        }
        if (pair == null && LocalBubbleReserve.current > 0.dp) Box(Modifier.fillMaxSize().safeDrawingPadding(), contentAlignment = Alignment.BottomCenter) {
            BottomBand()
        }
    }
    if (adding) AddHostDialog(
        onAdd={ model.add(it) },
        onAddWithOwnership={ label, ownership -> model.add(label, ownership = ownership) },
        onDismiss={ adding=false },
    )
    renaming?.let { id ->
        AlertDialog(onDismissRequest={ if (!state.busy) renaming=null }, title={ LiveOverModal(); Text("Rename machine") },
            text={ Column(verticalArrangement=Arrangement.spacedBy(12.dp)) {
                Text("Choose a name you recognize. This name is saved on this phone.",
                    style=MaterialTheme.typography.bodyMedium, color=VerdeColors.Muted)
                OutlinedTextField(renameLabel, { renameLabel=it.take(128) }, label={ Text("Machine name") },
                    singleLine=true, enabled=!state.busy, modifier=Modifier.fillMaxWidth())
                state.error?.let { Text(it, color=MaterialTheme.colorScheme.error) }
            } },
            confirmButton={ TextButton(enabled=renameLabel.isNotBlank() && !state.busy,
                onClick={ model.rename(id, renameLabel) { renaming=null } }) { Text(if (state.busy) "Saving…" else "Save") } },
            dismissButton={ TextButton(enabled=!state.busy, onClick={ renaming=null }) { Text("Cancel") } })
    }
    forgetting?.let { id ->
        val name = state.rows.find { it.saved.id == id }?.saved?.label ?: "host"
        AlertDialog(onDismissRequest={ forgetting=null },
            title={ LiveOverModal(); Text(forgetHostTitle(name)) },
            text={ Text(forgetHostMessage("phone")) },
            confirmButton={ TextButton(onClick={ forgetting=null; model.forget(id) }, modifier=Modifier.testTag(FORGET_HOST_CONFIRM)) {
                Text("Forget", color=VerdeColors.Danger) } },
            dismissButton={ TextButton(onClick={ forgetting=null }) { Text("Cancel") } })
    }
    confirmation?.let { (id, forget) ->
        val name = state.rows.find { it.saved.id == id }?.saved?.label ?: "host"
        AlertDialog(onDismissRequest={ confirmation=null },
            title={ LiveOverModal(); Text(if (forget) "Remove $name from this phone?" else "Sign out of $name?") },
            text={ Text(if (forget) "This removes the local credential and host trust. This device may remain listed on the desktop until you revoke it there."
                else "verde will revoke this phone's access to this host and remove its local credential and trust. Other hosts stay paired.") },
            confirmButton={ TextButton(onClick={ confirmation=null; model.signOut(id, forget) }) { Text(if (forget) "Remove anyway" else "Sign out") } },
            dismissButton={ TextButton(onClick={ confirmation=null }) { Text("Cancel") } })
    }
}

/** Names a new host; [onAdd] saves it and opens its pairing flow. Shared by Hosts and the top-bar switcher. */
@Composable
internal fun AddHostDialog(
    onAdd: (String) -> Unit,
    onDismiss: () -> Unit,
    onAddWithOwnership: ((String, String) -> Unit)? = null,
) {
    var label by rememberSaveable { mutableStateOf("") }
    var confirmOwned by rememberSaveable { mutableStateOf(false) }
    AlertDialog(onDismissRequest=onDismiss, title={ LiveOverModal(); Text("Add host") },
        text={
            Column(verticalArrangement=Arrangement.spacedBy(12.dp)) {
                OutlinedTextField(label, { label=it.take(128) }, label={ Text("Host name") }, singleLine=true)
                if (onAddWithOwnership != null) {
                    Row(verticalAlignment=Alignment.CenterVertically, horizontalArrangement=Arrangement.spacedBy(8.dp)) {
                        Checkbox(checked=confirmOwned, onCheckedChange={ confirmOwned=it })
                        Column {
                            Text("This is my computer", style=MaterialTheme.typography.bodyMedium)
                            Text("Allow auto-linking with my other authorized computers. Leave unchecked for shared or guest devices.",
                                style=MaterialTheme.typography.bodySmall, color=VerdeColors.Muted)
                        }
                    }
                }
            }
        },
        confirmButton={
            TextButton(onClick={
                if (onAddWithOwnership != null) {
                    onAddWithOwnership(label, if (confirmOwned) HostOwnership.OWNED else HostOwnership.UNCONFIRMED)
                } else {
                    onAdd(label)
                }
                onDismiss()
            }) { Text("Continue") }
        },
        dismissButton={ TextButton(onClick=onDismiss) { Text("Cancel") } })
}

@Composable
internal fun hostDotColor(row: HostRow): Color {
    val status = hostStatus(row)
    val colors = MaterialTheme.colorScheme
    return when {
        status == "Connected" -> colors.primary
        row.fatal || row.view?.auth_state == "repair_required" || status.startsWith("Unreachable") -> colors.error
        else -> colors.outline
    }
}

/** Keep destructive actions out of the everyday machine-switching flow. */
@Composable
private fun HostHeading(row: HostRow, selected: Boolean, enabled: Boolean, onOpen: (() -> Unit)?,
    onRename: () -> Unit, onMarkOwned: (() -> Unit)?, onMarkGuest: (() -> Unit)?, onSignOut: (() -> Unit)?,
    onForget: (() -> Unit)? = null) {
    var menu by remember(row.saved.id) { mutableStateOf(false) }
    val status = hostStatus(row)
    // S29: the row's clickable part is one named node; the actions button beside it stays its own target.
    val name = listOfNotNull(row.saved.label, status, "Selected".takeIf { selected }).joinToString(", ")
    Row(Modifier.fillMaxWidth().heightIn(min=64.dp), verticalAlignment=Alignment.CenterVertically,
        horizontalArrangement=Arrangement.spacedBy(12.dp)) {
    Row(Modifier.weight(1f).heightIn(min=64.dp)
        .then(if (onOpen != null) Modifier.clickable(role=Role.Button, onClickLabel=if (row.view?.auth_state == "paired") "Use ${row.saved.label}" else "Pair", onClick=onOpen) else Modifier)
        .nameOnly(name)
        .padding(vertical=8.dp), verticalAlignment=Alignment.CenterVertically,
        horizontalArrangement=Arrangement.spacedBy(12.dp)) {
        Surface(color=if (selected) VerdeColors.AccentWash else VerdeColors.PanelAlt,
            shape=MaterialTheme.shapes.small) {
            Icon(painterResource(R.drawable.host_machine), contentDescription=null,
                tint=if (selected) VerdeColors.Accent else VerdeColors.Muted,
                modifier=Modifier.padding(8.dp).size(24.dp))
        }
        Column(Modifier.weight(1f), verticalArrangement=Arrangement.spacedBy(2.dp)) {
            Text(row.saved.label, style=MaterialTheme.typography.bodyLarge, maxLines=2, overflow=TextOverflow.Ellipsis)
            Row(verticalAlignment=Alignment.CenterVertically, horizontalArrangement=Arrangement.spacedBy(6.dp)) {
                Box(Modifier.size(7.dp).background(hostDotColor(row), CircleShape))
                Text(status, style=MaterialTheme.typography.bodySmall, color=VerdeColors.Muted)
            }
        }
        // S21: the selected host shows a check, never "Use" again; others get a chevron.
        if (selected) Icon(Icons.Filled.Check, contentDescription=null, tint=VerdeColors.Accent)
        else if (onOpen != null) Icon(Icons.AutoMirrored.Filled.KeyboardArrowRight, contentDescription=null, tint=VerdeColors.Muted)
    }
        Box {
            IconButton(onClick={ menu=true }, enabled=enabled, modifier = Modifier.named("Actions for ${row.saved.label}")) {
                Icon(Icons.Filled.MoreVert, contentDescription = null, modifier=Modifier.rotate(90f))
            }
            DropdownMenu(expanded=menu, onDismissRequest={ menu=false }) {
                LiveOverMenu()
                DropdownMenuItem(text={ Text("Rename machine") }, leadingIcon={ Icon(Icons.Filled.Edit, contentDescription=null) },
                    onClick={ menu=false; onRename() })
                onMarkOwned?.let { markOwned ->
                    DropdownMenuItem(
                        text={ Text("Mark as my computer") },
                        onClick={ menu=false; markOwned() },
                    )
                }
                onMarkGuest?.let { markGuest ->
                    DropdownMenuItem(
                        text={ Text("Mark as shared / guest device") },
                        onClick={ menu=false; markGuest() },
                    )
                }
                if (onSignOut != null || onForget != null) HorizontalDivider()
                onSignOut?.let { signOut ->
                    DropdownMenuItem(text={ Text("Sign out of host", color=VerdeColors.Danger) },
                        onClick={ menu=false; signOut() })
                }
                onForget?.let { forget ->
                    DropdownMenuItem(text={ Text(FORGET_HOST_ACTION, color=VerdeColors.Danger) },
                        onClick={ menu=false; forget() })
                }
            }
        }
    }
}

internal const val FORGET_HOST_ACTION = "Forget this host"
internal const val FORGET_HOST_CONFIRM = "forget-host-confirm"
internal fun forgetHostTitle(name: String) = "Forget $name?"
/** Same words as iOS (`forgetHostMessage`): what Forget removes, and that the host isn't signed out. */
internal fun forgetHostMessage(device: String) =
    "This removes the pairing from this $device: its credential, host trust and cached chats. " +
        "It doesn't sign out on the host, so this $device may stay listed there until you revoke it on the desktop. " +
        "You can pair again any time."
/** Forget works offline and for any pairing state except mid-removal or while the core handle is down. */
internal fun canForgetHost(row: HostRow): Boolean =
    row.view != null && row.view.auth_state !in setOf("loading", "signing_out") && !row.busy &&
        row.operation?.state != "pending" && !row.fatal

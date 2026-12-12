package dev.verdeai.app

import android.content.Context
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Star
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.input.pointer.PointerIcon
import androidx.compose.ui.input.pointer.pointerHoverIcon
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp

// Keep only identities on disk. The roster remains authoritative for access, names and faces.
internal class CompanionQuickAccess(context: Context) {
    private val prefs = context.getSharedPreferences("verde-chat-list", Context.MODE_PRIVATE)
    private fun load(i: Int): CompanionIdentity? {
        val host = prefs.getString("pin.host.$i", null) ?: return null
        val id = prefs.getString("pin.id.$i", null) ?: return null
        return CompanionIdentity(host, id)
    }
    var favorite by mutableStateOf(load(0))
        private set
    var showOnPhone by mutableStateOf(prefs.getBoolean("pin.phone", false))
        private set
    var extras by mutableStateOf((1..2).mapNotNull(::load))
        private set

    val pins get() = listOfNotNull(favorite) + extras

    fun save(star: CompanionIdentity?, others: List<CompanionIdentity>, phone: Boolean) {
        val next = others.distinct().filter { it != star }.take(2)
        if (next == extras && favorite == star && phone == showOnPhone) return
        val order = listOf(star) + next
        val edit = prefs.edit().putBoolean("pin.phone", phone)
        for (i in 0..2) {
            edit.putString("pin.host.$i", order.getOrNull(i)?.hostId)
            edit.putString("pin.id.$i", order.getOrNull(i)?.companionId)
        }
        edit.apply()
        extras = next
        favorite = star
        showOnPhone = phone
    }

    // Never promote a namesake or change the favorite during a temporary disconnect.
    fun reconcile(state: DevicesState) {
        if (!state.loaded) return
        val valid = pins.filter { pin ->
            val device = state.devices.find { it.hostId == pin.hostId } ?: return@filter false
            if (device.view?.auth_state in HostsModel.WIPED) return@filter false
            val view = device.companions
            view == null || !view.loaded || view.loading || !device.synced ||
                !isHostOnlineForCompanions(device, state.networkAvailable) || view.companions.any { it.id == pin.companionId }
        }
        save(favorite?.takeIf { it in valid }, extras.filter { it in valid }, showOnPhone)
    }
}

@Composable
internal fun QuickAccessEditor(roster: UnifiedCompanionRoster, access: CompanionQuickAccess) {
    var open by rememberSaveable { mutableStateOf(false) }
    IconButton(onClick = { open = true }, modifier = Modifier.named("Quick access").pointerHoverIcon(PointerIcon.Hand)) {
        Icon(Icons.Filled.Star, null, tint = if (access.pins.isEmpty()) VerdeColors.Muted else VerdeColors.Accent)
    }
    if (!open) return
    var pins by rememberSaveable { mutableStateOf(access.extras.map { it.routeKey }) }
    var star by rememberSaveable { mutableStateOf(access.favorite?.routeKey) }
    var phone by rememberSaveable { mutableStateOf(access.showOnPhone) }
    AlertDialog(onDismissRequest = { open = false }, title = { LiveOverModal(); Text("Quick access") },
        text = {
            Column {
                androidx.compose.foundation.text.selection.SelectionContainer {
                    Text("Star a favorite for the header. Pin up to two more for the wide sidebar.")
                }
                LazyColumn(Modifier.weight(1f, fill = false)) {
                    // A powered-off host may have no roster on cold start. Keep its shortcuts removable.
                    val missing = access.pins.filter { pin ->
                        (pin.routeKey == star || pin.routeKey in pins) && roster.find(pin.hostId, pin.companionId) == null
                    }
                    items(missing, key = { it.routeKey }) { pin ->
                        val host = roster.offlineHosts.find { it.hostId == pin.hostId }?.label
                        val kind = if (pin.routeKey == star) "favorite" else "pin"
                        TextButton(onClick = {
                            if (star == pin.routeKey) star = null
                            pins = pins - pin.routeKey
                        }, modifier = Modifier.pointerHoverIcon(PointerIcon.Hand)) {
                            Text("Remove unavailable $kind" + (host?.let { " on $it" } ?: ""))
                        }
                    }
                    items(roster.entries, key = { it.identity.routeKey }) { item ->
                        val id = item.identity.routeKey
                        val starred = id == star
                        val label = "${item.entry.displayName} on ${item.hostLabel}"
                        val toggleStar = {
                            star = if (starred) null else id
                            pins = pins - id
                        }
                        Row(Modifier.fillMaxWidth().heightIn(min = 58.dp), verticalAlignment = Alignment.CenterVertically) {
                            Row(Modifier.weight(1f).heightIn(min = 48.dp)
                                .clickable(role = Role.Button, onClick = toggleStar).pointerHoverIcon(PointerIcon.Hand)
                                .nameOnly(if (starred) "Remove favorite $label" else "Make $label favorite"),
                                verticalAlignment = Alignment.CenterVertically) {
                                Icon(Icons.Filled.Star, null, tint = if (starred) VerdeColors.Accent else VerdeColors.Subtle)
                                Column(Modifier.padding(start = 10.dp)) {
                                    Text(item.entry.displayName, maxLines = 2, overflow = TextOverflow.Ellipsis)
                                    Text(item.hostLabel, color = VerdeColors.Muted, style = MaterialTheme.typography.bodySmall)
                                }
                            }
                            if (starred) Text("Favorite", color = VerdeColors.Accent, style = MaterialTheme.typography.labelMedium)
                            else {
                                val pinned = id in pins
                                Checkbox(checked = pinned, enabled = pinned || pins.size < 2,
                                    modifier = Modifier.named(if (pinned) "Unpin $label" else "Pin $label").pointerHoverIcon(PointerIcon.Hand),
                                    onCheckedChange = { pins = if (it) pins + id else pins - id })
                            }
                        }
                    }
                }
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    Text("Show pins on phone", Modifier.weight(1f))
                    Switch(checked = phone, onCheckedChange = { phone = it }, modifier = Modifier.named("Show pins on phone"))
                }
            }
        },
        dismissButton = { TextButton(onClick = { open = false }) { Text("Cancel") } },
        confirmButton = {
            TextButton(onClick = {
                fun resolve(key: String) = roster.entries.find { it.identity.routeKey == key }?.identity
                    ?: access.pins.find { it.routeKey == key }
                access.save(star?.let(::resolve), pins.mapNotNull(::resolve), phone)
                open = false
            }) { Text("Save") }
        })
}

@Composable
internal fun CompanionPinRow(pins: List<UnifiedCompanionEntry>, favorite: CompanionIdentity?, onOpen: (UnifiedCompanionEntry) -> Unit, onAll: () -> Unit) {
    Row(Modifier.fillMaxWidth().padding(horizontal = 8.dp).testTag("companion-pins")) {
        @Composable fun button(name: String, label: String, onClick: () -> Unit, host: String? = null, face: @Composable () -> Unit) {
            Column(Modifier.weight(1f).heightIn(min = 56.dp).clickable(role = Role.Button, onClick = onClick)
                .pointerHoverIcon(PointerIcon.Hand).nameOnly(label).padding(vertical = 4.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                Box(Modifier.size(36.dp), contentAlignment = Alignment.Center) { face() }
                Text(name, maxLines = 1, overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.labelSmall)
                if (host != null) Text(host, maxLines = 1, overflow = TextOverflow.Ellipsis,
                    style = MaterialTheme.typography.labelSmall, color = VerdeColors.Muted)
            }
        }
        for (item in pins) {
            val name = item.entry.displayName
            val duplicate = pins.count { it.entry.displayName == name } > 1
            button(name, "Open $name on ${item.hostLabel}", { onOpen(item) }, item.hostLabel.takeIf { duplicate }) {
                Box {
                    CompanionAvatar(item.entry.avatar, avatarStateOf(item.available, item.needsYou > 0, false), size = 34.dp, badges = false)
                    if (item.identity == favorite) FavoriteStar(Modifier.align(Alignment.BottomEnd))
                    if (item.needsYou > 0) NeedsBadge(item.needsYou, Modifier.align(Alignment.TopEnd))
                }
            }
        }
        button("All", "All companions", onAll) { Icon(Icons.Filled.MoreVert, null, Modifier.rotate(90f)) }
    }
}

@Composable
internal fun FavoriteStar(modifier: Modifier) {
    Icon(Icons.Filled.Star, null, modifier.size(15.dp), tint = VerdeColors.AccentHi)
}

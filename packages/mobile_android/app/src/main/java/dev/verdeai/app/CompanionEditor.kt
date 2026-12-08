package dev.verdeai.app

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowLeft
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowRight
import kotlinx.coroutines.launch
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.positionInParent
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.verdeai.core.*

/*
 * Companion settings (v2): the companion chips, Create (name, look with Cubby first, brain,
 * autonomy; scope is always `all`), Edit (name, Appearance sheet, Works across, autonomy, standing
 * orders, brain) and the device's voice settings.
 */

internal const val COMPANION_APPEARANCE = "companion-appearance"

internal enum class AppearanceTab(val label: String) { Look("Look"), Shape("Shape"), Color("Color") }

/** The Appearance sheet's tabs: Shape only for Cubby (contract §6). */
internal fun appearanceTabs(look: String): List<AppearanceTab> =
    if (AvatarLook.of(look) == AvatarLook.Cubby) AppearanceTab.entries else listOf(AppearanceTab.Look, AppearanceTab.Color)

/** "Cubby · Hexagon · Auto · follows theme" (the preview caption). */
internal fun appearanceCaption(spec: AvatarSpec, matchTheme: Boolean): String {
    val look = AvatarLook.of(spec.look)
    return listOfNotNull(look.label, AvatarShape.of(spec.shape).label.takeIf { look == AvatarLook.Cubby }, avatarColorLabel(spec.color, matchTheme))
        .joinToString(" · ")
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun CompanionSettingsSheet(companion: CompanionModel, manage: ManageModel, browse: BrowseState, voice: CompanionVoice? = null,
    live: LiveVoice? = null, transcript: TranscriptModel? = null, startOnBrain: Boolean = false,
    /** A2-8: opened to repair live voice: scroll to its API keys and highlight them. */
    focusLive: Boolean = false,
    /** Opened from "New companion": start on Create. */
    startAdding: Boolean = false,
    /** All paired devices so New companion offers a Home machine selector bound to the chosen daemon. */
    devices: DevicesState? = null,
    /** Preferred initial Home machine id when opening New companion. */
    initialCreateHostId: String? = null,
    /** Called with `(homeHostId, createdCompanionId)` right after creation succeeds. */
    onCreatedOnHost: ((String, String?) -> Unit)? = null,
    /** Called with the new companion's id (when known) right after creation succeeds. */
    onCreated: ((String?) -> Unit)? = null,
    onDismiss: () -> Unit) {
    var brain by remember { mutableStateOf(startOnBrain) }
    val transcriptState = transcript?.state?.collectAsState()?.value
    val sheetScroll = rememberScrollState()
    var liveTop by remember { mutableStateOf<Int?>(null) }
    var liveHighlight by remember { mutableStateOf(focusLive) }
    val liveMargin = with(androidx.compose.ui.platform.LocalDensity.current) { 12.dp.roundToPx() }
    LaunchedEffect(focusLive, liveTop != null) {
        if (!focusLive || liveTop == null) return@LaunchedEffect
        kotlinx.coroutines.delay(600)
        val top = liveTop ?: return@LaunchedEffect
        sheetScroll.animateScrollTo((top - liveMargin).coerceAtLeast(0))
        kotlinx.coroutines.delay(2_500)
        liveHighlight = false
    }
    if (brain) {
        CompanionBrainSheet(companion, manage, browse, transcript) { brain = false; if (startOnBrain) onDismiss() }
        return
    }
    val state by companion.state.collectAsState()
    val companions = state.companions.orEmpty()
    if (!startAdding && state.companions == null && devices == null) return
    val active = state.active
    var adding by rememberSaveable { mutableStateOf(startAdding) }
    val creating = adding || active == null
    val createHomes = remember(devices, browse, state) {
        if (devices != null && devices.devices.isNotEmpty()) {
            buildCreateCompanionHomes(devices, browse.hostId, state)
        } else {
            val hostId = browse.hostId
            if (hostId != null) {
                val label = browse.host?.label?.ifBlank { null } ?: browse.row?.saved?.label?.ifBlank { null } ?: hostId
                val online = browse.networkAvailable && browse.host?.phase == "ready"
                val view = state.view
                val reason = when {
                    !online -> "$label is offline. Reconnect to create a companion here."
                    view?.loaded != true -> "Connecting to $label\u2026"
                    !view.can_edit -> "$label does not allow creating companions right now."
                    companions.size >= MAX_COMPANIONS -> "$label already has $MAX_COMPANIONS companions."
                    else -> null
                }
                listOf(
                    CreateCompanionHome(
                        hostId = hostId,
                        canonicalHostId = browse.host?.runtime_id?.takeIf { it.isNotBlank() } ?: hostId,
                        label = label,
                        available = online && reason == null,
                        unavailableReason = reason,
                        companionCount = companions.size,
                        companions = companions,
                        workspaces = browse.workspaces?.items.orEmpty(),
                    ),
                )
            } else emptyList()
        }
    }
    var confirmRemove by remember { mutableStateOf(false) }
    LaunchedEffect(Unit) { companion.clearSaveError() }
    ModalBottomSheet(dragHandle = { TopModalDragHandle() }, onDismissRequest = onDismiss, containerColor = VerdeColors.Panel,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        modifier = Modifier.testTag(COMPANION_SETTINGS), contentWindowInsets = { WindowInsets(0) }, scrimColor = Color.Unspecified) {
        SheetDismissBackdrop(onDismiss)
        LiveOverModal()
        Column(Modifier.fillMaxWidth().heightIn(max = sheetMaxContentHeight() - 48.dp).navigationBarsPadding()) {
            SheetHeader(if (creating) "New companion" else "Companion settings", onDismiss)
            Column(Modifier.fillMaxWidth().weight(1f, fill = false).verticalScroll(sheetScroll).padding(bottom = 24.dp)) {
                if (companions.isNotEmpty()) {
                    VerdeSection("Companions")
                    Row(Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()).padding(horizontal = 12.dp).selectableGroup(),
                        horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        companions.forEach { entry ->
                            val selected = entry.id == active?.id && !adding
                            FilterChip(selected = selected, onClick = { adding = false; if (entry.id != active?.id) companion.switchTo(entry.id) },
                                enabled = state.canEdit, label = { Text(entry.displayName, maxLines = 1) },
                                leadingIcon = { CompanionAvatar(entry.avatar, CompanionState.Idle, size = 24.dp, badges = false) })
                        }
                        if (companions.size < MAX_COMPANIONS) FilterChip(selected = adding, onClick = { adding = true },
                            enabled = state.canEdit, label = { Text("Add") }, modifier = Modifier.testTag("companion-add"),
                            leadingIcon = { Icon(Icons.Filled.Add, contentDescription = null, modifier = Modifier.size(18.dp)) })
                    }
                }
                if (creating) CreateCompanion(
                    companion, manage, state, browse, companions,
                    homes = createHomes,
                    initialHostId = initialCreateHostId ?: browse.hostId,
                    onCancel = { if (startAdding) onDismiss() else adding = false },
                    onCreated = { hostId, id ->
                        adding = false
                        if (onCreatedOnHost != null) onCreatedOnHost(hostId, id)
                        else if (onCreated != null) onCreated(id)
                    },
                )
                else if (active != null) key(active.id) {
                    EditCompanion(companion, state, browse, companions, active, companionBrainLabel(active, transcriptState),
                        onRemove = { confirmRemove = true }, onDone = onDismiss, onBrain = { brain = true })
                }
                if (voice != null) {
                    HorizontalDivider(Modifier.padding(vertical = 8.dp), color = VerdeColors.Border)
                    VoiceSettings(voice)
                }
                if (live != null) {
                    HorizontalDivider(Modifier.padding(vertical = 8.dp), color = VerdeColors.Border)
                    Box(Modifier.fillMaxWidth().onGloballyPositioned { liveTop = it.positionInParent().y.toInt() }
                        .then(if (liveHighlight) Modifier.padding(horizontal = 4.dp)
                            .border(2.dp, VerdeColors.Accent, RoundedCornerShape(12.dp)) else Modifier)) {
                        Column { LiveVoiceSettings(live) }
                    }
                }
            }
        }
    }
    if (confirmRemove && active != null) AlertDialog(onDismissRequest = { confirmRemove = false },
        title = { LiveOverModal(); Text("Delete ${active.displayName}?") },
        text = { Text("${active.displayName}, its conversation and its memory are deleted from the host. You can't undo this.") },
        confirmButton = { TextButton(onClick = { confirmRemove = false; companion.remove(active.id) }) { Text("Delete", color = MaterialTheme.colorScheme.error) } },
        dismissButton = { TextButton(onClick = { confirmRemove = false }) { Text("Cancel") } })
}

// ---- Create ----

@Composable
private fun CreateCompanion(companion: CompanionModel, manage: ManageModel, state: CompanionUiState, browse: BrowseState,
    companions: List<CompanionEntry>, homes: List<CreateCompanionHome> = emptyList(), initialHostId: String? = browse.hostId,
    onCancel: () -> Unit, onCreated: (String, String?) -> Unit) {
    // Keep the chosen Home machine destination anchored by stable hostId across refreshes/disconnects.
    var selectedHostId by rememberSaveable { mutableStateOf<String?>(null) }
    var selectedHostLabel by rememberSaveable { mutableStateOf<String?>(null) }
    val resolvedHome = remember(homes, selectedHostId, selectedHostLabel, initialHostId) {
        resolveSelectedCreateHome(homes, selectedHostId, selectedHostLabel, initialHostId)
    }
    LaunchedEffect(resolvedHome?.hostId, resolvedHome?.label) {
        if (selectedHostId == null && resolvedHome != null) {
            selectedHostId = resolvedHome.hostId
            selectedHostLabel = resolvedHome.label
        } else if (resolvedHome != null && resolvedHome.hostId == selectedHostId && resolvedHome.label.isNotBlank()) {
            selectedHostLabel = resolvedHome.label
        }
    }
    val targetCompanions = resolvedHome?.companions ?: companions
    val targetWorkspaces = resolvedHome?.workspaces ?: browse.workspaces?.items.orEmpty()
    // Cubby is first and preselected.
    var look by rememberSaveable { mutableStateOf(AvatarLook.Cubby.id) }
    var shape by rememberSaveable { mutableStateOf(AvatarShape.Cube.id) }
    var color by rememberSaveable { mutableStateOf("auto") }
    var name by rememberSaveable { mutableStateOf(suggestedName(targetCompanions, AvatarLook.Cubby.label)) }
    var edited by rememberSaveable { mutableStateOf(false) }
    var autonomy by rememberSaveable { mutableStateOf(Autonomy.Steady) }
    var provider by rememberSaveable { mutableStateOf("") }
    var model by rememberSaveable { mutableStateOf("") }
    var effort by rememberSaveable { mutableStateOf("") }
    var speed by rememberSaveable { mutableStateOf("") }
    /** null = All workspaces; otherwise the selected workspace ids, applied after create. */
    var scopeIds by remember { mutableStateOf<List<String>?>(null) }
    var choosingScope by rememberSaveable { mutableStateOf(false) }
    val homeAvailable = resolvedHome?.canCreate ?: state.canEdit
    val enabled = homeAvailable && !state.saving
    val problem = companionNameProblem(name, targetCompanions)
    val spec = AvatarSpec(look, shape, color)
    val prefs = companionArtPrefs()

    // Home machine selector near the top of every New companion flow.
    if (resolvedHome != null || homes.isNotEmpty()) {
        VerdeSection("Home machine")
        val displayedHomes = remember(homes, resolvedHome) {
            if (resolvedHome != null && homes.none { it.hostId == resolvedHome.hostId }) listOf(resolvedHome) + homes else homes
        }
        if (displayedHomes.size <= 1) {
            val single = displayedHomes.firstOrNull() ?: resolvedHome!!
            Row(
                Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 2.dp)
                    .clip(RoundedCornerShape(10.dp))
                    .background(VerdeColors.PanelAlt)
                    .border(1.dp, if (single.canCreate) VerdeColors.Border else VerdeColors.Warning, RoundedCornerShape(10.dp))
                    .padding(horizontal = 12.dp, vertical = 10.dp)
                    .semantics(mergeDescendants = true) {}
                    .testTag("companion-create-home-single"),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Text(single.label, style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.SemiBold, modifier = Modifier.weight(1f))
                if (!single.canCreate) {
                    Text("Unavailable", style = MaterialTheme.typography.labelSmall, color = VerdeColors.Warning)
                }
            }
        } else {
            Row(
                Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()).padding(horizontal = 16.dp).selectableGroup()
                    .testTag("companion-create-home-picker"),
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                displayedHomes.forEach { home ->
                    val selected = home.hostId == resolvedHome?.hostId
                    FilterChip(
                        selected = selected,
                        onClick = {
                            if (home.hostId != selectedHostId) {
                                selectedHostId = home.hostId
                                selectedHostLabel = home.label
                                // Rebind provider/model/workspaces to the newly chosen home while preserving form identity fields.
                                provider = ""; model = ""; effort = ""; speed = ""
                                scopeIds = null
                                companion.clearSaveError()
                            }
                        },
                        enabled = !state.saving,
                        label = {
                            Text(if (home.canCreate) home.label else "${home.label} (offline)", maxLines = 1, overflow = TextOverflow.Ellipsis)
                        },
                        modifier = Modifier.testTag("companion-create-home-${home.hostId}"),
                    )
                }
            }
        }
        resolvedHome?.unavailableReason?.let { reason ->
            Text(
                reason,
                Modifier.padding(horizontal = 16.dp, vertical = 4.dp).testTag("companion-create-home-unavailable"),
                style = MaterialTheme.typography.bodySmall,
                color = VerdeColors.Warning,
            )
        }
    }

    // R2.3: a swipe carousel of looks with the live preview on top; the thumbnails below and the
    // previous/next buttons (keyboard, TalkBack) move the same pager.
    val looks = AvatarLook.entries
    val pager = androidx.compose.foundation.pager.rememberPagerState(initialPage = looks.indexOf(AvatarLook.of(look)).coerceAtLeast(0)) { looks.size }
    val pagerScope = rememberCoroutineScope()
    LaunchedEffect(pager.currentPage) {
        val picked = looks[pager.currentPage].id
        if (picked != look) {
            look = picked
            if (!edited) name = suggestedName(targetCompanions, AvatarLook.of(picked).label)
        }
    }
    fun goTo(page: Int) { pagerScope.launch { pager.animateScrollToPage(page.coerceIn(0, looks.size - 1)) } }
    Row(Modifier.fillMaxWidth().padding(top = 8.dp), verticalAlignment = Alignment.CenterVertically) {
        IconButton(onClick = { goTo(pager.currentPage - 1) }, enabled = pager.currentPage > 0, modifier = Modifier.named("Previous look")) {
            Icon(Icons.AutoMirrored.Filled.KeyboardArrowLeft, null)
        }
        androidx.compose.foundation.pager.HorizontalPager(pager, Modifier.weight(1f).height(124.dp).testTag("companion-look-carousel")) { page ->
            Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                CompanionAvatar(spec.copy(look = looks[page].id), CompanionState.Thinking, size = 110.dp, badges = false,
                    description = companionAvatarLabel(cleanCompanionName(name), looks[page], CompanionState.Idle))
            }
        }
        IconButton(onClick = { goTo(pager.currentPage + 1) }, enabled = pager.currentPage < looks.size - 1, modifier = Modifier.named("Next look")) {
            Icon(Icons.AutoMirrored.Filled.KeyboardArrowRight, null)
        }
    }
    Text("Look: ${AvatarLook.of(look).label} \u00b7 swipe for more", Modifier.fillMaxWidth().padding(top = 2.dp, bottom = 4.dp),
        style = MaterialTheme.typography.bodySmall, color = VerdeColors.Subtle, textAlign = TextAlign.Center)
    LookRow(spec, !state.saving) { picked -> goTo(looks.indexOf(AvatarLook.of(picked))) }
    // R1: appearance inline. Shape (Cubby only), then Color; the preview above follows both.
    if (AvatarLook.of(look) == AvatarLook.Cubby) {
        VerdeSection("Shape")
        Box(Modifier.padding(horizontal = 16.dp)) {
            ChoiceCells(ChoiceGrid(AvatarShape.entries, { it.id == shape }, { it.label }, "shape") { shape = it.id }) { s ->
                CompanionAvatar(spec.copy(shape = s.id), CompanionState.Idle, size = 40.dp, badges = false, still = true)
            }
        }
    }
    VerdeSection("Color")
    Column(Modifier.padding(horizontal = 16.dp)) { ColorChoices(color, prefs.matchThemeColors, reset = false) { color = it } }
    VerdeSection("Name it")
    Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp), verticalAlignment = Alignment.CenterVertically) {
        OutlinedTextField(name, onValueChange = { name = clipUtf8(it.replace('\n', ' '), MAX_COMPANION_NAME_BYTES); edited = true },
            singleLine = true, enabled = !state.saving, isError = edited && problem != null,
            supportingText = { Text(if (edited && problem != null) problem else "The name everyone sees. The look is just the costume.") },
            modifier = Modifier.weight(1f).testTag("companion-new-name"))
        TextButton(onClick = { name = rollName(targetCompanions, name); edited = true }, enabled = !state.saving,
            modifier = Modifier.named("Suggest a name").testTag("companion-roll-name")) { Text("🎲") }
    }
    BrainPicker(
        manage = manage,
        browse = browse,
        choice = BrainChoice(provider, model, effort, speed),
        enabled = enabled,
        targetHostId = resolvedHome?.hostId,
        targetWorkspaces = targetWorkspaces,
    ) { c -> provider = c.provider; model = c.model; effort = c.effort; speed = c.speed }
    AutonomyPicker(autonomy, !state.saving) { autonomy = it }
    // "↔ Works across: All workspaces ▾": create always starts as `all`; Only selected is applied right after.
    val reach = targetWorkspaces.filter { it.workspace_id != COMPANIONS_WORKSPACE_ID }
    Row(Modifier.testTag("companion-create-scope").fillMaxWidth().heightIn(min = 48.dp).padding(horizontal = 16.dp, vertical = 4.dp)
        .clip(RoundedCornerShape(10.dp)).border(1.dp, VerdeColors.Border, RoundedCornerShape(10.dp))
        .clickable(enabled = enabled, role = Role.Button, onClickLabel = "Change where it works") { choosingScope = true }
        .nameOnly("Works across: ${scopeChoiceText(scopeIds, reach)}").padding(horizontal = 12.dp), verticalAlignment = Alignment.CenterVertically) {
        Text("\u2194 Works across: ${scopeChoiceText(scopeIds, reach)}", Modifier.weight(1f), style = MaterialTheme.typography.bodyMedium)
        Text("\u25be", color = VerdeColors.Subtle)
    }
    if (choosingScope) ScopeDialog(scopeIds?.let { ids -> CompanionEntry("", "", scope = CompanionScope.`selected`, scope_workspace_ids = ids) },
        reach, onDismiss = { choosingScope = false }) { patch ->
        choosingScope = false
        scopeIds = if (patch.scope == "selected") patch.scopeWorkspaceIds else null
    }
    state.saveError?.let { Text(it, Modifier.padding(horizontal = 16.dp), color = MaterialTheme.colorScheme.error) }
    if (resolvedHome == null && !state.canEdit && !state.saving) Text("Connect to the host to create companions.", Modifier.padding(horizontal = 16.dp), color = VerdeColors.Muted)
    Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp), horizontalArrangement = Arrangement.End) {
        if (companions.isNotEmpty() || homes.size > 1) TextButton(onClick = onCancel, modifier = Modifier.testTag("companion-create-cancel")) { Text("Cancel") }
        val clean = cleanCompanionName(name)
        Button(onClick = {
            val draft = CompanionDraft(name = clean, look = look, shape = shape, color = color, autonomy = autonomy.wire.name,
                provider = provider, model = model, effort = effort, speed = speed)
            val targetHost = resolvedHome?.hostId
            if (targetHost != null) {
                if (!resolvedHome.canCreate) return@Button
                companion.createOnHost(targetHost, draft, scopeIds) { createdHost, id ->
                    onCreated(createdHost, id)
                }
            } else {
                companion.create(draft) { id ->
                    val ids = scopeIds
                    if (id != null && ids != null) companion.update(id, CompanionPatch(scope = "selected", scopeWorkspaceIds = ids))
                    onCreated(browse.hostId.orEmpty(), id)
                }
            }
        }, enabled = enabled && problem == null && provider.isNotEmpty() && model.isNotEmpty(), shape = MaterialTheme.shapes.small,
            modifier = Modifier.testTag("companion-create")) {
            Text(if (state.saving) "Creating…" else "Meet ${clean.ifEmpty { "your companion" }}")
        }
    }
}

/** A brain: harness + model + (R3) reasoning effort + speed; "" = not chosen yet / the harness default. */
internal data class BrainChoice(val provider: String = "", val model: String = "", val effort: String = "", val speed: String = "")

/** R3: the effort and speed the composer would pick for [provider]/[model]; null until that catalog has loaded. */
internal fun defaultEffortSpeed(chat: ManageNewChat?, provider: String, model: String): Pair<String, String>? {
    if (chat == null || chat.loading || chat.selection.provider != provider || (model.isNotEmpty() && chat.selection.model != model)) return null
    val c = chat.catalogs
    val effort = chat.selection.effort?.takeIf { e -> c.efforts.any { it.id == e } } ?: ""
    val speed = chat.selection.speed?.takeIf { s -> c.speeds.size > 1 && c.speeds.any { it.id == s } } ?: ""
    return effort to speed
}

/**
 * R1/R3: an explicit harness and model, never a "default" entry, then Effort and Speed when the
 * harness and model offer them. Everything comes from the new-chat catalog (the composer's source);
 * the harness defaults to the new-chat default (else the first available, else Claude), and model,
 * effort and speed to that harness's defaults, re-defaulted when the harness (or model) changes.
 */
@Composable
private fun BrainPicker(manage: ManageModel, browse: BrowseState, choice: BrainChoice, enabled: Boolean,
    targetHostId: String? = null, targetWorkspaces: List<Workspace>? = null, onPick: (BrainChoice) -> Unit) {
    val manageState by manage.state.collectAsState()
    val useRemoteHost = targetHostId != null && targetHostId != manageState.hostId
    val hostManageView by produceState<ManageView?>(initialValue = null, key1 = targetHostId, key2 = useRemoteHost) {
        if (useRemoteHost && targetHostId != null) {
            manage.observeHost(targetHostId).collect { value = it }
        } else {
            value = null
        }
    }
    val effectiveView = if (useRemoteHost) hostManageView else manageState.view
    val ws = mostRecentOpenWorkspace(targetWorkspaces ?: browse.workspaces?.items.orEmpty())?.workspace_id.orEmpty()
    // The catalog follows the chosen harness and model on the selected home machine.
    LaunchedEffect(ws, choice.provider, choice.model, targetHostId, manageState.hostId, effectiveView != null) {
        if (ws.isNotEmpty() && effectiveView != null) {
            val sel = ChatSelection(provider = choice.provider.ifEmpty { null }, model = choice.model.ifEmpty { null })
            if (useRemoteHost && targetHostId != null) manage.selectOnHost(targetHostId, ws, sel)
            else manage.select(ws, sel)
        }
    }
    val chat = effectiveView?.new_chat?.takeIf { it.workspace_id == ws }
    val current by rememberUpdatedState(choice)
    var defaulted by remember(targetHostId) { mutableStateOf<Pair<String, String>?>(null) }
    LaunchedEffect(chat, choice.provider, choice.model, targetHostId) {
        val c = current
        if (c.provider.isEmpty()) { defaultHarness(chat)?.let { onPick(BrainChoice(it)) }; return@LaunchedEffect }
        if (c.model.isEmpty()) { defaultModel(chat, c.provider)?.let { onPick(c.copy(model = it)) }; return@LaunchedEffect }
        // Effort and speed default once per harness + model.
        if (defaulted != c.provider to c.model) defaultEffortSpeed(chat, c.provider, c.model)?.let { (e, s) ->
            defaulted = c.provider to c.model
            onPick(c.copy(effort = e, speed = s))
        }
    }
    val providers = chat?.providers.orEmpty()
    val catalog = chat?.takeIf { it.selection.provider == choice.provider && !it.loading }?.catalogs
    val models = catalog?.models.orEmpty()
    VerdeSection("Brain")
    Picker("Harness", providers.find { it.id == choice.provider }?.label ?: providerName(choice.provider) ?: "Loading\u2026", providers, enabled,
        providerIcons = choice.provider.isNotEmpty(), selectedId = choice.provider) { if (it != choice.provider) onPick(BrainChoice(it)) }
    Picker("Model", models.find { it.id == choice.model }?.label ?: choice.model.ifEmpty { "Loading\u2026" }, models, enabled && models.isNotEmpty(),
        selectedId = choice.model) { if (it != choice.model) onPick(choice.copy(model = it, effort = "", speed = "")) }
    val efforts = catalog?.efforts.orEmpty().takeIf { chat?.selection?.model == choice.model }.orEmpty()
    if (efforts.isNotEmpty()) Picker("Effort", efforts.find { it.id == choice.effort }?.label ?: "Default", efforts, enabled, selectedId = choice.effort) {
        onPick(choice.copy(effort = it))
    }
    val speeds = catalog?.speeds.orEmpty().takeIf { it.size > 1 && chat?.selection?.model == choice.model }.orEmpty()
    if (speeds.isNotEmpty()) Picker("Speed", speeds.find { it.id == choice.speed }?.label ?: "Standard", speeds, enabled, selectedId = choice.speed) {
        onPick(choice.copy(speed = it))
    }
}

@Composable
private fun AutonomyPicker(selected: Autonomy, enabled: Boolean, onPick: (Autonomy) -> Unit) {
    VerdeSection("How independent?")
    Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp).selectableGroup()) {
        Autonomy.entries.forEach { option ->
            Row(Modifier.testTag("companion-autonomy-${option.wire.name}").fillMaxWidth().heightIn(min = 48.dp)
                .selectable(selected = selected == option, enabled = enabled, role = Role.RadioButton) { onPick(option) }
                .nameOnly("${option.label}, ${option.detail}", selected = selected == option).padding(vertical = 6.dp), verticalAlignment = Alignment.CenterVertically) {
                RadioButton(selected = selected == option, onClick = null, enabled = enabled)
                Column(Modifier.padding(start = 12.dp)) {
                    Text(option.label, style = MaterialTheme.typography.bodyLarge)
                    Text(option.detail, style = MaterialTheme.typography.bodySmall, color = VerdeColors.Subtle)
                }
            }
        }
    }
}

// ---- Edit ----

@Composable
private fun EditCompanion(companion: CompanionModel, state: CompanionUiState, browse: BrowseState,
    companions: List<CompanionEntry>, active: CompanionEntry, brain: String, onRemove: () -> Unit, onDone: () -> Unit, onBrain: () -> Unit) {
    var name by rememberSaveable { mutableStateOf(active.name) }
    var orders by rememberSaveable { mutableStateOf(active.orders) }
    var autonomy by rememberSaveable { mutableStateOf(Autonomy.of(active.autonomy)) }
    var routinesFreely by rememberSaveable { mutableStateOf(active.routines_freely) }
    var appearance by rememberSaveable { mutableStateOf(false) }
    var choosingScope by rememberSaveable { mutableStateOf(false) }
    val enabled = state.canEdit
    val problem = companionNameProblem(name, companions, exceptId = active.id)
    val prefs = companionArtPrefs()
    val workspaces = browse.workspaces?.items.orEmpty().filter { it.workspace_id != active.workspace_id }

    VerdeSection("Name")
    OutlinedTextField(name, onValueChange = { name = clipUtf8(it.replace('\n', ' '), MAX_COMPANION_NAME_BYTES) },
        singleLine = true, enabled = enabled, isError = problem != null, supportingText = problem?.let { { Text(it) } },
        modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp).testTag("companion-name"))
    VerdeSection("Appearance")
    // The look is applied at once from its own sheet (like the mockup's Done).
    Row(Modifier.testTag("companion-appearance-row").fillMaxWidth().heightIn(min = 56.dp).clickable(enabled = enabled, onClickLabel = "Change appearance", role = Role.Button) { appearance = true }
        .nameOnly("Appearance: ${appearanceCaption(active.avatar, prefs.matchThemeColors)}")
        .padding(horizontal = 16.dp, vertical = 6.dp), verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp)) {
        CompanionAvatar(active.avatar, CompanionState.Idle, size = 44.dp, badges = false)
        Text(appearanceCaption(active.avatar, prefs.matchThemeColors), Modifier.weight(1f), style = MaterialTheme.typography.bodyMedium,
            maxLines = 2, overflow = TextOverflow.Ellipsis)
        Text("›", style = MaterialTheme.typography.titleMedium, color = VerdeColors.Subtle)
    }
    VerdeSection("Works across")
    Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp).selectableGroup()) {
        val all = active.scope != CompanionScope.`selected`
        ScopeRow("All workspaces", "New ones too", all, enabled, "companion-scope-all") {
            companion.update(active.id, CompanionPatch(scope = "all"))
        }
        ScopeRow("Only selected…", if (all) null else scopeLabel(active), !all, enabled, "companion-scope-selected") { choosingScope = true }
    }
    AutonomyPicker(autonomy, enabled) { autonomy = it }
    VerdeSection("Routines")
    Row(Modifier.testTag("companion-routines-freely").fillMaxWidth().heightIn(min = 56.dp)
        .toggleable(routinesFreely, enabled = enabled, role = Role.Switch) { routinesFreely = it }
        .nameOnly("May create routines freely, ${cleanCompanionName(name).ifEmpty { "Your companion" }} adds routines without asking first.")
        .padding(horizontal = 16.dp, vertical = 6.dp), verticalAlignment = Alignment.CenterVertically) {
        Column(Modifier.weight(1f).padding(end = 12.dp)) {
            Text("May create routines freely", style = MaterialTheme.typography.bodyLarge)
            Text("Off: each proposed routine waits for your approval in Needs you.", style = MaterialTheme.typography.bodySmall, color = VerdeColors.Subtle)
        }
        Switch(checked = routinesFreely, onCheckedChange = null, enabled = enabled)
    }
    VerdeSection("Standing orders")
    OutlinedTextField(orders, onValueChange = { orders = clipUtf8(it, MAX_COMPANION_ORDERS_BYTES) }, enabled = enabled,
        minLines = 3, maxLines = 8, placeholder = { Text("Always run the tests before calling work done.") },
        supportingText = { Text("Sent with every message to ${cleanCompanionName(name).ifEmpty { "your companion" }}.") },
        modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp))
    VerdeSection("Brain")
    Row(Modifier.testTag("companion-brain-row").fillMaxWidth().heightIn(min = 48.dp).clickable(onClickLabel = "Change brain", onClick = onBrain)
        .nameOnly("Brain: $brain")
        .padding(horizontal = 16.dp, vertical = 8.dp), verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(10.dp)) {
        ProviderGlyph(active.provider.ifEmpty { null })
        Text(brain, Modifier.weight(1f), style = MaterialTheme.typography.bodyMedium, maxLines = 1, overflow = TextOverflow.Ellipsis)
        Text("›", style = MaterialTheme.typography.titleMedium, color = VerdeColors.Subtle)
    }
    state.saveError?.let { msg ->
        // Errors are content: long-press (or select) to copy.
        SelectionContainer { Text(msg, Modifier.padding(horizontal = 16.dp), color = MaterialTheme.colorScheme.error) }
    }
    if (state.view?.can_edit != true) Text("Connect to the host to change companions.", Modifier.padding(horizontal = 16.dp), color = VerdeColors.Muted)
    Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp), verticalAlignment = Alignment.CenterVertically) {
        TextButton(onClick = onRemove, enabled = enabled) { Text("Delete", color = MaterialTheme.colorScheme.error) }
        Spacer(Modifier.weight(1f))
        Button(onClick = {
            companion.update(active.id, CompanionPatch(name = cleanCompanionName(name), orders = cleanOrders(orders), autonomy = autonomy.wire.name,
                routinesFreely = routinesFreely), onSaved = onDone)
        }, enabled = enabled && problem == null, shape = MaterialTheme.shapes.small) {
            Text(if (state.saving) "Saving…" else "Save")
        }
    }
    if (appearance) AppearanceSheet(active.avatar, onDismiss = { appearance = false }) { next ->
        appearance = false
        companion.update(active.id, CompanionPatch(look = next.look, shape = next.shape, color = next.color))
    }
    if (choosingScope) WorkspaceScopeDialog(workspaces, active.scope_workspace_ids.toSet(), onDismiss = { choosingScope = false }) { ids ->
        choosingScope = false
        companion.update(active.id, CompanionPatch(scope = "selected", scopeWorkspaceIds = ids))
    }
}

@Composable
private fun ScopeRow(title: String, detail: String?, selected: Boolean, enabled: Boolean, tag: String, onClick: () -> Unit) {
    Row(Modifier.testTag(tag).fillMaxWidth().heightIn(min = 48.dp).selectable(selected = selected, enabled = enabled, role = Role.RadioButton, onClick = onClick)
        .nameOnly(listOfNotNull(title, detail).joinToString(", "), selected = selected).padding(vertical = 6.dp),
        verticalAlignment = Alignment.CenterVertically) {
        RadioButton(selected = selected, onClick = null, enabled = enabled)
        Column(Modifier.padding(start = 12.dp)) {
            Text(title, style = MaterialTheme.typography.bodyLarge)
            detail?.let { Text(it, style = MaterialTheme.typography.bodySmall, color = VerdeColors.Subtle) }
        }
    }
}

/** Only selected…: the workspaces this companion may work in (at least one). */
@Composable
private fun WorkspaceScopeDialog(workspaces: List<Workspace>, initial: Set<String>, onDismiss: () -> Unit, onSave: (List<String>) -> Unit) {
    var picked by remember { mutableStateOf(initial.filter { id -> workspaces.any { it.workspace_id == id } }.toSet()) }
    AlertDialog(onDismissRequest = onDismiss, title = { LiveOverModal(); Text("Works across") },
        text = {
            Column(Modifier.heightIn(max = 420.dp).verticalScroll(rememberScrollState()).testTag("companion-scope-list")) {
                if (workspaces.isEmpty()) Text("No workspaces yet.")
                workspaces.forEach { ws ->
                    val on = ws.workspace_id in picked
                    Row(Modifier.fillMaxWidth().heightIn(min = 48.dp)
                        .toggleable(on, role = Role.Checkbox) { picked = if (it) picked + ws.workspace_id else picked - ws.workspace_id }
                        .nameOnly(ws.label, state = if (on) "Selected" else "Not selected"), verticalAlignment = Alignment.CenterVertically) {
                        Checkbox(checked = on, onCheckedChange = null)
                        Text(ws.label, Modifier.padding(start = 12.dp), maxLines = 1, overflow = TextOverflow.Ellipsis)
                    }
                }
            }
        },
        confirmButton = { TextButton(onClick = { onSave(workspaces.map { it.workspace_id }.filter { it in picked }) }, enabled = picked.isNotEmpty()) { Text("Save") } },
        dismissButton = { TextButton(onClick = onDismiss) { Text("Cancel") } })
}

// ---- Appearance sheet (mockup §2b) ----

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun AppearanceSheet(initial: AvatarSpec, onDismiss: () -> Unit, onDone: (AvatarSpec) -> Unit) {
    var look by rememberSaveable { mutableStateOf(AvatarLook.of(initial.look).id) }
    var shape by rememberSaveable { mutableStateOf(AvatarShape.of(initial.shape).id) }
    var color by rememberSaveable { mutableStateOf(effectiveAvatarColor(initial.color, true)) }
    var tab by rememberSaveable { mutableStateOf(if (AvatarLook.of(initial.look) == AvatarLook.Cubby) AppearanceTab.Shape else AppearanceTab.Color) }
    val tabs = appearanceTabs(look)
    if (tab !in tabs) tab = AppearanceTab.Look
    val spec = AvatarSpec(look, shape, color)
    val prefs = companionArtPrefs()
    ModalBottomSheet(dragHandle = { TopModalDragHandle() }, onDismissRequest = onDismiss, containerColor = VerdeColors.Panel,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true), modifier = Modifier.testTag(COMPANION_APPEARANCE)) {
        LiveOverModal()
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(horizontal = 16.dp).padding(bottom = 24.dp)) {
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                Text("Appearance", Modifier.weight(1f), style = MaterialTheme.typography.titleLarge)
                Button(onClick = { onDone(spec) }, shape = MaterialTheme.shapes.small, modifier = Modifier.testTag("appearance-done")) { Text("Done") }
            }
            // Tabs: a radio group (Tab/arrows move, Enter/Space picks).
            Row(Modifier.fillMaxWidth().padding(vertical = 8.dp).selectableGroup(), horizontalArrangement = Arrangement.spacedBy(6.dp, Alignment.CenterHorizontally)) {
                tabs.forEach { t ->
                    val on = t == tab
                    Box(Modifier.testTag("appearance-tab-${t.name}").clip(RoundedCornerShape(14.dp)).background(if (on) VerdeColors.PanelMuted else Color.Transparent)
                        .selectable(selected = on, role = Role.Tab) { tab = t }.nameOnly("${t.label} tab", selected = on)
                        .heightIn(min = 40.dp).padding(horizontal = 14.dp, vertical = 8.dp),
                        contentAlignment = Alignment.Center) {
                        Text(t.label, color = if (on) VerdeColors.Text else VerdeColors.Muted,
                            fontWeight = if (on) FontWeight.SemiBold else FontWeight.Normal)
                    }
                }
            }
            Box(Modifier.fillMaxWidth().padding(vertical = 4.dp), contentAlignment = Alignment.Center) {
                CompanionAvatar(spec, CompanionState.Idle, size = 120.dp, badges = false,
                    description = "Preview, ${appearanceCaption(spec, prefs.matchThemeColors)}")
            }
            Text(appearanceCaption(spec, prefs.matchThemeColors), Modifier.fillMaxWidth().padding(bottom = 10.dp),
                style = MaterialTheme.typography.bodySmall, color = VerdeColors.Subtle, textAlign = TextAlign.Center)
            Column(Modifier.fillMaxWidth().background(VerdeColors.Background, RoundedCornerShape(16.dp)).padding(12.dp)) {
                when (tab) {
                    AppearanceTab.Look -> ChoiceGrid(AvatarLook.entries, { it.id == look }, { it.label }, "look") { l ->
                        look = l.id
                        if (l == AvatarLook.Cubby) tab = AppearanceTab.Shape
                    }.also { ChoiceCells(it) { l -> CompanionAvatar(spec.copy(look = l.id), CompanionState.Idle, size = 46.dp, badges = false) } }
                    AppearanceTab.Shape -> ChoiceGrid(AvatarShape.entries, { it.id == shape }, { it.label }, "shape") { shape = it.id }
                        .also { ChoiceCells(it) { s -> CompanionAvatar(spec.copy(look = AvatarLook.Cubby.id, shape = s.id), CompanionState.Idle, size = 44.dp, badges = false) } }
                    AppearanceTab.Color -> ColorChoices(color, prefs.matchThemeColors) { color = it }
                }
            }
            if (AvatarLook.of(look) != AvatarLook.Cubby) Text("Shapes are only offered for the Cubby look.", Modifier.padding(top = 8.dp),
                style = MaterialTheme.typography.bodySmall, color = VerdeColors.Subtle)
        }
    }
}

/** A grid of pickable cells, five per row. */
private class ChoiceGrid<T>(val items: List<T>, val selected: (T) -> Boolean, val label: (T) -> String, val tag: String, val onPick: (T) -> Unit)

@Composable
private fun <T> ChoiceCells(grid: ChoiceGrid<T>, art: @Composable (T) -> Unit) {
    Column(Modifier.fillMaxWidth().selectableGroup(), verticalArrangement = Arrangement.spacedBy(6.dp)) {
        grid.items.chunked(5).forEach { row ->
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                row.forEach { item ->
                    val on = grid.selected(item)
                    Column(Modifier.testTag("${grid.tag}-${grid.label(item)}").weight(1f).clip(RoundedCornerShape(14.dp))
                        .border(2.dp, if (on) VerdeColors.Muted else Color.Transparent, RoundedCornerShape(14.dp))
                        .selectable(selected = on, role = Role.RadioButton) { grid.onPick(item) }
                        .nameOnly(grid.label(item), selected = on).padding(3.dp),
                        horizontalAlignment = Alignment.CenterHorizontally) {
                        art(item)
                        Text(grid.label(item), style = MaterialTheme.typography.labelSmall, color = VerdeColors.Subtle, maxLines = 1)
                    }
                }
                repeat(5 - row.size) { Spacer(Modifier.weight(1f)) }
            }
        }
    }
}

/** Auto (default) / Original / 12 swatches / Reset to default. */
@Composable
private fun ColorChoices(color: String, matchTheme: Boolean, reset: Boolean = true, onPick: (String) -> Unit) {
    Text("Auto follows your theme" + (if (matchTheme) "" else " (theme matching is off in Settings, so Auto uses Original)") +
        ". Original keeps Verde's colors.", Modifier.padding(bottom = 8.dp), style = MaterialTheme.typography.bodySmall, color = VerdeColors.Subtle)
    val cells: List<Pair<String, String>> = listOf("auto" to "Auto \u00b7 follows theme", "original" to "Original colors") +
        COMPANION_SWATCHES.map { it to "Color $it" }
    Column(Modifier.fillMaxWidth().selectableGroup(), verticalArrangement = Arrangement.spacedBy(10.dp)) {
        cells.chunked(7).forEach { row ->
            // Equal cells that share the row's width, so seven always fit between the margins.
            Row(Modifier.fillMaxWidth()) {
                row.forEach { (id, label) ->
                    val on = color == id
                    val fill: Brush = when (id) {
                        "auto" -> Brush.sweepGradient(listOf(VerdeColors.Accent, VerdeColors.Warning, VerdeColors.Danger, Color(0xFF5AA9FF), VerdeColors.Accent))
                        "original" -> Brush.sweepGradient(listOf(Color(0xFF50C878), Color(0xFF50C878), Color(0xFFFBBF24), Color(0xFFFBBF24)))
                        else -> Brush.linearGradient(listOf(parseHexColor(id) ?: Color.Gray, parseHexColor(id) ?: Color.Gray))
                    }
                    Box(Modifier.testTag("color-$id").weight(1f).heightIn(min = 44.dp).selectable(selected = on, role = Role.RadioButton) { onPick(id) }.nameOnly(label, selected = on), contentAlignment = Alignment.Center) {
                        Box(Modifier.size(34.dp).border(2.dp, if (on) VerdeColors.Muted else Color.Transparent, CircleShape).padding(3.dp)
                            .background(fill, CircleShape), contentAlignment = Alignment.Center) {
                            when (id) {
                                "auto" -> Text("A", fontWeight = FontWeight.Bold, color = Color.White, style = MaterialTheme.typography.labelSmall)
                                "original" -> Text("O", fontWeight = FontWeight.Bold, color = Color(0xFF111111), style = MaterialTheme.typography.labelSmall)
                                else -> if (on) Icon(Icons.Filled.Check, contentDescription = null, tint = Color(0xFF111111), modifier = Modifier.size(16.dp))
                            }
                        }
                    }
                }
                repeat(7 - row.size) { Spacer(Modifier.weight(1f)) }
            }
        }
    }
    Text(avatarColorLabel(color, matchTheme), Modifier.padding(top = 6.dp).testTag("color-selected"), style = MaterialTheme.typography.labelMedium)
    if (reset) TextButton(onClick = { onPick("auto") }, modifier = Modifier.testTag("color-reset")) { Text("Reset to default (Auto)") }
}

/** "All workspaces" or the selected names ("verde, cloud" / "3 workspaces"). */
internal fun scopeChoiceText(ids: List<String>?, workspaces: List<Workspace>): String {
    if (ids == null) return "All workspaces"
    val names = ids.mapNotNull { id -> workspaces.find { it.workspace_id == id }?.label }
    return if (names.size in 1..2) names.joinToString(", ") else "${ids.size} workspaces"
}

/** Create's look picker: one scrolling row, Cubby first. */
@Composable
private fun LookRow(spec: AvatarSpec, enabled: Boolean, onPick: (String) -> Unit) {
    // Content padding (not outer padding): the first and last tiles rest inside the 16dp side
    // margins, aligned with the section headings, while the row still scrolls edge to edge.
    androidx.compose.foundation.lazy.LazyRow(Modifier.fillMaxWidth().selectableGroup().testTag("companion-look-row"),
        contentPadding = PaddingValues(horizontal = 16.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        items(AvatarLook.entries.size, key = { AvatarLook.entries[it].id }) { index ->
            val look = AvatarLook.entries[index]
            val on = AvatarLook.of(spec.look) == look
            Column(Modifier.testTag("look-${look.id}").width(72.dp).background(if (on) VerdeColors.AccentWash else VerdeColors.PanelAlt, RoundedCornerShape(12.dp))
                .border(1.dp, if (on) VerdeColors.Accent else VerdeColors.Border, RoundedCornerShape(12.dp))
                .selectable(selected = on, enabled = enabled, role = Role.RadioButton) { onPick(look.id) }
                .nameOnly(look.label, selected = on).padding(6.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                CompanionAvatar(spec.copy(look = look.id), CompanionState.Idle, size = 46.dp, badges = false)
                Text(look.label, style = MaterialTheme.typography.labelMedium)
            }
        }
    }
}

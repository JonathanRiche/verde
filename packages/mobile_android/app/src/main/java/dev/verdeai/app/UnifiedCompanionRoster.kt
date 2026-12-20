package dev.verdeai.app

import dev.verdeai.core.CompanionAvatarRing
import dev.verdeai.core.CompanionCrew
import dev.verdeai.core.CompanionCrewIndexView
import dev.verdeai.core.CompanionEntry
import dev.verdeai.core.CompanionView
import dev.verdeai.core.Workspace

/*
 * Live, unified companion roster across every authorized paired Verde daemon.
 * Reuses AllDevices' per-host projections and core subscriptions, deduplicates
 * repeated routes to the same canonical daemon (runtime_id), preserves distinct
 * companions even when they share an identical display name, drops revoked
 * hosts immediately without stale access, and drives the 0 / 1 / 2+ sidebar
 * companion entry rule.
 */

internal val REVOKED_COMPANION_AUTH = setOf("unpaired", "signing_out", "signed_out", "repair_required")
private val REVOKED_ERROR_CODES = setOf("repair_required", "runtime_changed", "access_revoked", "permission_denied", "unauthorized")

internal data class CompanionIdentity(val hostId: String, val companionId: String) {
    val routeKey: String get() = "$hostId\u001f$companionId"
}

internal data class UnifiedCompanionEntry(
    val hostId: String,
    val canonicalHostId: String,
    val hostLabel: String,
    val entry: CompanionEntry,
    val available: Boolean,
    val activeOnHost: Boolean,
    val needsYou: Int,
    val workspaces: List<Workspace> = emptyList(),
    val status: DeviceStatus = DeviceStatus.Online,
    val questions: List<ChatQuestionCard>? = null,
) {
    val identity: CompanionIdentity get() = CompanionIdentity(hostId, entry.id)
    val key: String get() = "$hostId:${entry.id}"
}

internal sealed interface SidebarCompanionAction {
    data class DirectOpen(val hostId: String, val companionId: String) : SidebarCompanionAction
    data object OpenList : SidebarCompanionAction
    data object OpenEmptyOrCreate : SidebarCompanionAction
    data object OpenLoading : SidebarCompanionAction
}

internal data class UnifiedCompanionRoster(
    val entries: List<UnifiedCompanionEntry> = emptyList(),
    val anyLoading: Boolean = false,
    val anySupported: Boolean = false,
    val offlineHosts: List<DeviceProjection> = emptyList(),
    val revokedHosts: Set<String> = emptySet(),
) {
    /** Companions currently accessible on authorized connected daemons (counts companions, not devices). */
    val accessibleCount: Int get() = entries.count { it.available }
    val totalCount: Int get() = entries.size
    val totalNeedsYou: Int get() = entries.sumOf { it.needsYou }
    val multiHost: Boolean get() = entries.map { it.canonicalHostId }.distinct().size > 1

    /**
     * Sidebar companion entry behavior:
     * - 2+ companions anywhere (including same host): one unified selectable list
     * - exactly 1 accessible companion across hosts: open it directly on its authoritative home
     * - 1 offline known companion: open the unified list showing offline state (never wrong-host create)
     * - 0 companions while authorized hosts are still loading: loading state
     * - 0 companions once settled: existing empty/create flow
     */
    val action: SidebarCompanionAction
        get() = when {
            entries.size >= 2 -> SidebarCompanionAction.OpenList
            entries.size == 1 -> if (entries[0].available) {
                SidebarCompanionAction.DirectOpen(entries[0].hostId, entries[0].entry.id)
            } else {
                SidebarCompanionAction.OpenList
            }
            anyLoading -> SidebarCompanionAction.OpenLoading
            else -> SidebarCompanionAction.OpenEmptyOrCreate
        }

    fun find(hostId: String, companionId: String): UnifiedCompanionEntry? =
        entries.firstOrNull { it.hostId == hostId && it.entry.id == companionId }

    fun findByThread(hostId: String, workspaceId: String, threadId: String): UnifiedCompanionEntry? =
        entries.firstOrNull { it.hostId == hostId && it.entry.workspace_id == workspaceId && it.entry.thread_id == threadId }

    fun companionThreadKeys(): Set<String> =
        entries.mapNotNull { e -> e.entry.thread_id.takeIf { it.isNotEmpty() }?.let { "${e.hostId}\u001f$it" } }.toSet()
}

internal fun isCompanionHostRevoked(device: DeviceProjection): Boolean {
    val view = device.view ?: return false
    if (view.auth_state in REVOKED_COMPANION_AUTH) return true
    if (view.trust_proposal != null) return true
    if (view.error?.code in REVOKED_ERROR_CODES) return true
    if (view.phase == "ready" && view.scopes.isNotEmpty() && "chat:read" !in view.scopes) return true
    return false
}

internal fun canonicalHostIdOf(device: DeviceProjection): String =
    device.view?.runtime_id?.takeIf { it.isNotBlank() } ?: device.hostId

internal fun isHostOnlineForCompanions(device: DeviceProjection, networkAvailable: Boolean): Boolean {
    val view = device.view ?: return false
    if (!networkAvailable || device.row?.fatal == true) return false
    if (isCompanionHostRevoked(device)) return false
    if (view.phase != "ready") return false
    if (view.connection_notice && view.connection in setOf("failed", "reconnecting", "offline")) return false
    return true
}

internal fun buildUnifiedCompanionRoster(
    state: DevicesState,
    activeHostId: String?,
    activeHostCompanion: CompanionUiState? = null,
    activeNeeds: dev.verdeai.core.CompanionNeedsYouView? = null,
): UnifiedCompanionRoster {
    val revoked = LinkedHashSet<String>()
    val candidates = mutableListOf<DeviceProjection>()
    for (device in state.devices) {
        if (isCompanionHostRevoked(device)) {
            revoked.add(device.hostId)
        } else {
            candidates.add(device)
        }
    }

    // Deduplicate repeated routes to the same authoritative daemon (same canonical runtime_id).
    // Prefer an online route, then one with loaded companions, then the active host, then catalog order.
    fun effectiveView(d: DeviceProjection): CompanionView? =
        d.companions ?: activeHostCompanion?.takeIf { it.hostId == d.hostId }?.view

    fun routeRank(d: DeviceProjection): Int {
        var score = 0
        if (isHostOnlineForCompanions(d, state.networkAvailable)) score += 8
        val v = effectiveView(d)
        if (v?.loaded == true) score += 4
        if (v?.supported == true) score += 2
        if (d.hostId == activeHostId) score += 1
        return score
    }

    val chosenByCanonical = LinkedHashMap<String, DeviceProjection>()
    for (device in candidates) {
        val canonical = canonicalHostIdOf(device)
        val prev = chosenByCanonical[canonical]
        if (prev == null || routeRank(device) > routeRank(prev)) {
            chosenByCanonical[canonical] = device
        }
    }

    val entries = mutableListOf<UnifiedCompanionEntry>()
    val seenIds = HashSet<Pair<String, String>>()
    val offlineHosts = mutableListOf<DeviceProjection>()
    var anyLoading = false
    var anySupported = false

    for ((canonical, device) in chosenByCanonical) {
        val status = deviceStatus(device, state.networkAvailable)
        val online = isHostOnlineForCompanions(device, state.networkAvailable)
        val view = effectiveView(device)
        val workspaces = device.workspaces?.items.orEmpty()
        val hostLabel = device.label.ifBlank { device.view?.label?.ifBlank { null } ?: device.hostId }

        if (view != null && !view.supported) continue
        if (view != null && view.supported) anySupported = true

        val loaded = view?.loaded == true
        if (!loaded) {
            if (status == DeviceStatus.Offline || (!online && device.view != null && device.view!!.phase == "failed")) {
                offlineHosts.add(device)
            } else if (view?.error == null) {
                anyLoading = true
                // Authorized paired host still connecting/loading companions may support them.
                anySupported = true
            }
            continue
        }

        if (!online && view.companions.isEmpty()) {
            offlineHosts.add(device)
            continue
        }

        for (raw in view.companions) {
            if (!seenIds.add(canonical to raw.id)) continue
            val normalized = raw.copy(workspace_id = companionWorkspaceId(raw, workspaces))
            val isActiveOnHost = normalized.id == view.active_id
            val questions = if (device.view.supportsQuestions()) companionQuestions(device.questions, normalized) else null
            val cards = activeNeeds.takeIf { device.hostId == activeHostId && activeHostCompanion?.hostId == device.hostId }
            val count = if (questions != null) questions.size + companionNeeds(cards, normalized.id, true).size
                else normalized.needs_you.toInt().coerceAtLeast(0)
            entries.add(
                UnifiedCompanionEntry(
                    hostId = device.hostId,
                    canonicalHostId = canonical,
                    hostLabel = hostLabel,
                    entry = normalized,
                    available = online,
                    activeOnHost = isActiveOnHost,
                    needsYou = count,
                    questions = questions,
                    workspaces = workspaces,
                    status = status,
                ),
            )
        }
    }

    return UnifiedCompanionRoster(
        entries = entries,
        anyLoading = anyLoading,
        anySupported = anySupported,
        offlineHosts = offlineHosts,
        revokedHosts = revoked,
    )
}

/** Last selected sidebar companion anchored by stable `(hostId, companionId)` identity. */
internal data class RetainedSidebarCompanion(
    val hostId: String,
    val companionId: String,
    val entry: UnifiedCompanionEntry,
)

/**
 * Resolved sidebar companion entry presentation and tap action.
 *
 * Rules:
 * - Retain the last selected `(homeHostId, companionId)` across thread switches and refreshes.
 * - Never fall back to the yellow no-companion placeholder while a retained/known companion exists
 *   or while authorized hosts are still loading/refreshing.
 * - Show empty/create state ONLY when the global roster is confirmed empty.
 * - Open the picker ONLY when > 1 companions exist globally.
 */
internal data class SidebarCompanionDisplay(
    val selected: UnifiedCompanionEntry?,
    val retained: RetainedSidebarCompanion?,
    val action: SidebarCompanionAction,
    val confirmedEmpty: Boolean,
    val showPicker: Boolean,
    val showAvatar: Boolean,
)

internal fun resolveSidebarCompanionSelection(
    roster: UnifiedCompanionRoster,
    devices: DevicesState,
    retained: RetainedSidebarCompanion?,
    activeHostId: String?,
    activeHostCompanion: CompanionEntry? = null,
): SidebarCompanionDisplay {
    val validRetained: RetainedSidebarCompanion? = retained?.let { prev ->
        val live = roster.find(prev.hostId, prev.companionId)
        if (live != null) {
            RetainedSidebarCompanion(live.hostId, live.entry.id, live)
        } else {
            val revoked = prev.hostId in roster.revokedHosts
            val hostProj = devices.devices.find { it.hostId == prev.hostId }
            val removedHost = devices.loaded && hostProj == null
            val confirmedGone = hostProj?.companions?.let { v ->
                v.loaded && v.companions.none { it.id == prev.companionId }
            } == true
            if (revoked || removedHost || confirmedGone) null else prev
        }
    }

    val selected: UnifiedCompanionEntry? = when {
        roster.entries.size == 1 -> roster.entries[0]
        validRetained != null -> validRetained.entry
        roster.entries.isNotEmpty() -> {
            roster.entries.firstOrNull { it.hostId == activeHostId && activeHostCompanion != null && it.entry.id == activeHostCompanion.id }
                ?: roster.entries.firstOrNull { it.entry.lead }
                ?: roster.entries.first()
        }
        else -> null
    }

    val nextRetained = selected?.let { RetainedSidebarCompanion(it.hostId, it.entry.id, it) } ?: validRetained
    val anyAuthorizedHostLoaded = devices.devices.any { d ->
        !isCompanionHostRevoked(d) && d.companions?.loaded == true && d.companions.supported
    }
    val confirmedEmpty = selected == null &&
        roster.entries.isEmpty() &&
        !roster.anyLoading &&
        roster.offlineHosts.isEmpty() &&
        devices.loaded &&
        (anyAuthorizedHostLoaded || devices.devices.none { !isCompanionHostRevoked(it) })

    val showPicker = roster.entries.size > 1
    val action = when {
        showPicker -> SidebarCompanionAction.OpenList
        selected != null -> if (selected.available) {
            SidebarCompanionAction.DirectOpen(selected.hostId, selected.entry.id)
        } else {
            SidebarCompanionAction.OpenList
        }
        confirmedEmpty -> SidebarCompanionAction.OpenEmptyOrCreate
        else -> SidebarCompanionAction.OpenLoading
    }
    return SidebarCompanionDisplay(
        selected = selected,
        retained = nextRetained,
        action = action,
        confirmedEmpty = confirmedEmpty,
        showPicker = showPicker,
        showAvatar = selected != null || confirmedEmpty,
    )
}

/** One eligible or pinned Home machine destination for the New companion flow. */
internal data class CreateCompanionHome(
    val hostId: String,
    val canonicalHostId: String,
    val label: String,
    val available: Boolean,
    val unavailableReason: String? = null,
    val companionCount: Int = 0,
    val companions: List<CompanionEntry> = emptyList(),
    val workspaces: List<Workspace> = emptyList(),
) {
    val canCreate: Boolean get() = available && unavailableReason == null
}

/**
 * Sources actual paired daemon hosts with stable identity and permission to create a companion,
 * deduplicating repeated routes to the same canonical `runtime_id`.
 */
internal fun buildCreateCompanionHomes(
    state: DevicesState,
    activeHostId: String?,
    activeHostCompanion: CompanionUiState? = null,
): List<CreateCompanionHome> {
    fun effectiveView(d: DeviceProjection): CompanionView? =
        d.companions ?: activeHostCompanion?.takeIf { it.hostId == d.hostId }?.view

    fun hasCreatePermission(d: DeviceProjection): Boolean {
        val view = d.view ?: return true
        if (view.phase == "ready" && view.scopes.isNotEmpty() && "chat:write" !in view.scopes) return false
        return true
    }

    fun routeRank(d: DeviceProjection): Int {
        var score = 0
        if (isHostOnlineForCompanions(d, state.networkAvailable)) score += 8
        val v = effectiveView(d)
        if (v?.loaded == true) score += 4
        if (v?.supported == true) score += 2
        if (d.hostId == activeHostId) score += 1
        return score
    }

    val chosenByCanonical = LinkedHashMap<String, DeviceProjection>()
    for (device in state.devices) {
        if (device.row != null && !isPairedDevice(device.row)) continue
        if (isCompanionHostRevoked(device)) continue
        if (!hasCreatePermission(device)) continue
        val view = effectiveView(device)
        if (view != null && !view.supported) continue
        val canonical = canonicalHostIdOf(device)
        val prev = chosenByCanonical[canonical]
        if (prev == null || routeRank(device) > routeRank(prev)) {
            chosenByCanonical[canonical] = device
        }
    }

    return chosenByCanonical.map { (canonical, device) ->
        val online = isHostOnlineForCompanions(device, state.networkAvailable)
        val view = effectiveView(device)
        val label = device.label.ifBlank { device.view?.label?.ifBlank { null } ?: device.hostId }
        val companions = view?.takeIf { it.loaded }?.companions.orEmpty()
        val reason = when {
            !online -> "$label is offline. Reconnect to create a companion here."
            view == null || !view.loaded -> "Connecting to $label\u2026"
            !view.can_edit -> "$label does not allow creating companions right now."
            companions.size >= MAX_COMPANIONS -> "$label already has $MAX_COMPANIONS companions."
            else -> null
        }
        CreateCompanionHome(
            hostId = device.hostId,
            canonicalHostId = canonical,
            label = label,
            available = online && reason == null,
            unavailableReason = reason,
            companionCount = companions.size,
            companions = companions,
            workspaces = device.workspaces?.items.orEmpty(),
        )
    }
}

/**
 * Resolves the currently selected Home machine in New companion without silently jumping to
 * another host if the chosen destination refreshes, disconnects, or loses permission.
 */
internal fun resolveSelectedCreateHome(
    homes: List<CreateCompanionHome>,
    selectedHostId: String?,
    selectedHostLabel: String? = null,
    fallbackHostId: String? = null,
): CreateCompanionHome? {
    if (!selectedHostId.isNullOrEmpty()) {
        homes.firstOrNull { it.hostId == selectedHostId }?.let { return it }
        val label = selectedHostLabel?.takeIf { it.isNotBlank() } ?: selectedHostId
        return CreateCompanionHome(
            hostId = selectedHostId,
            canonicalHostId = selectedHostId,
            label = label,
            available = false,
            unavailableReason = "$label is unavailable. Reconnect or choose another home machine.",
        )
    }
    if (!fallbackHostId.isNullOrEmpty()) {
        homes.firstOrNull { it.hostId == fallbackHostId && it.canCreate }?.let { return it }
    }
    return homes.firstOrNull { it.canCreate } ?: homes.firstOrNull()
}

/** One row in the companion chat header switcher dropdown. */
internal data class CompanionSwitcherItem(
    val hostId: String,
    val companionId: String,
    val displayName: String,
    val lead: Boolean,
    val hostLabel: String,
    val avatar: AvatarSpec,
    val available: Boolean,
    val isCurrent: Boolean,
    val avatarState: CompanionState,
    val avatarRing: CompanionAvatarRing = CompanionAvatarRing.`none`,
) {
    val identity: CompanionIdentity get() = CompanionIdentity(hostId, companionId)
    val subtitle: String
        get() = when {
            hostLabel.isNotBlank() && !available -> "$hostLabel \u00b7 Offline"
            hostLabel.isNotBlank() -> hostLabel
            !available -> "Offline"
            else -> ""
        }
}

/**
 * Builds the companion switcher dropdown items across all paired hosts, always marking the current
 * companion and ensuring the current companion is listed even when the unified roster is empty or
 * still loading.
 */
internal fun buildCompanionSwitcherItems(
    roster: UnifiedCompanionRoster?,
    currentHostId: String,
    currentEntry: CompanionEntry,
    currentHostLabel: String?,
    fallbackCompanions: List<CompanionEntry> = emptyList(),
    currentAvailable: Boolean = true,
    activeCrew: CompanionCrew? = null,
    crewIndex: CompanionCrewIndexView? = null,
    hostCrews: Map<String, CompanionCrew> = emptyMap(),
    hostCrewIndices: Map<String, CompanionCrewIndexView> = emptyMap(),
): List<CompanionSwitcherItem> {
    fun ringFor(hostId: String, entry: CompanionEntry): CompanionAvatarRing {
        val crew = hostCrews[hostId] ?: activeCrew.takeIf { hostId.isEmpty() || hostId == currentHostId }
        val index = hostCrewIndices[hostId] ?: crewIndex.takeIf { hostId.isEmpty() || hostId == currentHostId }
        return companionAvatarRing(entry.id, entry.workspace_id, entry.thread_id, crew, index)
    }
    val rosterEntries = roster?.entries.orEmpty()
    if (rosterEntries.isNotEmpty()) {
        val items = rosterEntries.map { item ->
            val current = item.entry.id == currentEntry.id &&
                (currentHostId.isEmpty() || item.hostId == currentHostId)
            val state = when {
                !item.available -> CompanionState.Blocked
                item.needsYou > 0 -> CompanionState.Waiting
                else -> CompanionState.Idle
            }
            CompanionSwitcherItem(
                hostId = item.hostId,
                companionId = item.entry.id,
                displayName = item.entry.displayName,
                lead = item.entry.lead,
                hostLabel = item.hostLabel,
                avatar = item.entry.avatar,
                available = item.available,
                isCurrent = current,
                avatarState = state,
                avatarRing = ringFor(item.hostId, item.entry),
            )
        }.toMutableList()
        if (items.none { it.isCurrent }) {
            items.add(
                0,
                CompanionSwitcherItem(
                    hostId = currentHostId,
                    companionId = currentEntry.id,
                    displayName = currentEntry.displayName,
                    lead = currentEntry.lead,
                    hostLabel = currentHostLabel.orEmpty(),
                    avatar = currentEntry.avatar,
                    available = currentAvailable,
                    isCurrent = true,
                    avatarState = if (currentAvailable) CompanionState.Idle else CompanionState.Blocked,
                    avatarRing = ringFor(currentHostId, currentEntry),
                ),
            )
        }
        return items
    }
    val localList = if (fallbackCompanions.any { it.id == currentEntry.id }) {
        fallbackCompanions
    } else {
        listOf(currentEntry) + fallbackCompanions.filter { it.id != currentEntry.id }
    }
    val label = currentHostLabel.orEmpty()
    return localList.map { entry ->
        CompanionSwitcherItem(
            hostId = currentHostId,
            companionId = entry.id,
            displayName = entry.displayName,
            lead = entry.lead,
            hostLabel = label,
            avatar = entry.avatar,
            available = currentAvailable,
            isCurrent = entry.id == currentEntry.id,
            avatarState = if (currentAvailable) CompanionState.Idle else CompanionState.Blocked,
            avatarRing = ringFor(currentHostId, entry),
        )
    }
}

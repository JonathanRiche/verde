package dev.verdeai.app

import dev.verdeai.core.*
import org.junit.Assert.*
import org.junit.Test

/**
 * Pure JVM unit tests for [UnifiedCompanionRoster] and host-qualified routing rules:
 * - 0 / 1 / 2+ companions across single and multiple authorized daemons (counts companions, not devices)
 * - Identical names across hosts and on the same host (stable host + companion identity)
 * - Deduplication of repeated routes to the same canonical daemon (`runtime_id`)
 * - Initial loading vs empty/create flow
 * - Offline availability vs immediate revocation purge (no stale access or wrong-host fallback)
 * - Direct notification routing for a known companion even when 2+ companions exist
 */
class UnifiedCompanionRosterTest {
    private fun hostView(
        hostId: String,
        label: String,
        runtimeId: String = "rt-$hostId",
        phase: String = "ready",
        authState: String = "paired",
        scopes: List<String> = listOf("chat:read", "chat:write"),
        connectionNotice: Boolean = false,
        connection: String = "ready",
        trustProposal: TrustProposal? = null,
        error: LocalError? = null,
    ) = HostView(
        host_id = hostId,
        label = label,
        https_url = "https://$hostId.local",
        runtime_id = runtimeId,
        instance_id = "inst-$hostId",
        phase = phase,
        lifecycle = Lifecycle.foreground,
        auth_state = authState,
        sync_state = if (phase == "ready") "ready" else "loading",
        capabilities = emptyList(),
        scopes = scopes,
        retry_at_ms = null,
        trust_proposal = trustProposal,
        update_required = false,
        error = error,
        connection = connection,
        connection_notice = connectionNotice,
    )

    private fun companion(
        id: String,
        name: String,
        threadId: String = "th-$id",
        needsYou: Long = 0L,
        lead: Boolean = false,
    ) = CompanionEntry(
        id = id,
        name = name,
        look = CompanionLook.cubby,
        workspace_id = COMPANIONS_WORKSPACE_ID,
        thread_id = threadId,
        needs_you = needsYou,
        lead = lead,
    )

    private fun device(
        hostId: String,
        label: String,
        companions: List<CompanionEntry>? = emptyList(),
        loaded: Boolean = true,
        supported: Boolean = true,
        activeId: String = companions?.firstOrNull()?.id.orEmpty(),
        runtimeId: String = "rt-$hostId",
        phase: String = "ready",
        authState: String = "paired",
        scopes: List<String> = listOf("chat:read", "chat:write"),
        connectionNotice: Boolean = false,
        connection: String = "ready",
        trustProposal: TrustProposal? = null,
        error: LocalError? = null,
    ): DeviceProjection {
        val view = hostView(hostId, label, runtimeId, phase, authState, scopes, connectionNotice, connection, trustProposal, error)
        val cView = companions?.let {
            CompanionView(
                loaded = loaded,
                loading = !loaded,
                saving = false,
                supported = supported,
                can_edit = phase == "ready" && authState == "paired",
                revision = 1L,
                active_id = activeId,
                companions = it,
                crew = CompanionCrew(loaded = false, loading = false, workspace_id = "", thread_id = "", links = emptyList()),
            )
        }
        return DeviceProjection(
            hostId = hostId,
            label = label,
            row = HostRow(SavedHost(hostId, label), view),
            companions = cView,
            synced = phase == "ready",
        )
    }

    @Test
    fun zeroCompanionsAcrossTwoReadyHostsUsesEmptyCreateFlow() {
        val state = DevicesState(
            devices = listOf(
                device("h1", "Lightning", emptyList()),
                device("h2", "SLS", emptyList()),
            ),
            loaded = true,
        )
        val roster = buildUnifiedCompanionRoster(state, activeHostId = "h1")
        assertEquals(0, roster.accessibleCount)
        assertEquals(0, roster.totalCount)
        assertFalse(roster.anyLoading)
        assertTrue(roster.anySupported)
        assertEquals(SidebarCompanionAction.OpenEmptyOrCreate, roster.action)
    }

    @Test
    fun zeroCompanionsWhileAHostIsStillLoadingWaitsInsteadOfCreateFlow() {
        val state = DevicesState(
            devices = listOf(
                device("h1", "Lightning", emptyList(), loaded = true),
                device("h2", "SLS", companions = null, loaded = false),
            ),
            loaded = true,
        )
        val roster = buildUnifiedCompanionRoster(state, activeHostId = "h1")
        assertEquals(0, roster.totalCount)
        assertTrue(roster.anyLoading)
        assertEquals(SidebarCompanionAction.OpenLoading, roster.action)
    }

    @Test
    fun singleAccessibleCompanionAcrossMultipleDevicesOpensDirectlyEvenOnNonActiveHost() {
        // Active host SLS has 0 companions; Lightning has 1 companion ("Juniper").
        // Sidebar counts companions (1), NOT devices (2), and opens Lightning's Juniper directly!
        val state = DevicesState(
            devices = listOf(
                device("sls", "SLS", emptyList()),
                device("lightning", "Lightning", listOf(companion("cmp_j", "Juniper", lead = true))),
            ),
            loaded = true,
        )
        val roster = buildUnifiedCompanionRoster(state, activeHostId = "sls")
        assertEquals(1, roster.accessibleCount)
        assertEquals(1, roster.totalCount)
        assertEquals(SidebarCompanionAction.DirectOpen("lightning", "cmp_j"), roster.action)
    }

    @Test
    fun twoCompanionsOnSameHostOpensUnifiedSelectableList() {
        val state = DevicesState(
            devices = listOf(
                device("lightning", "Lightning", listOf(
                    companion("cmp_1", "Juniper", lead = true),
                    companion("cmp_2", "Sage"),
                )),
            ),
            loaded = true,
        )
        val roster = buildUnifiedCompanionRoster(state, activeHostId = "lightning")
        assertEquals(2, roster.accessibleCount)
        assertEquals(SidebarCompanionAction.OpenList, roster.action)
        assertEquals(listOf("Lightning", "Lightning"), roster.entries.map { it.hostLabel })
    }

    @Test
    fun identicalNamesAcrossHostsAndSameHostKeepDistinctStableIdentities() {
        val state = DevicesState(
            devices = listOf(
                device("lightning", "Lightning", listOf(
                    companion("cmp_a", "Juniper", threadId = "th-a"),
                    companion("cmp_b", "Juniper", threadId = "th-b"),
                )),
                device("sls", "SLS", listOf(
                    companion("cmp_a", "Juniper", threadId = "th-a"),
                )),
            ),
            loaded = true,
        )
        val roster = buildUnifiedCompanionRoster(state, activeHostId = "lightning")
        assertEquals(3, roster.totalCount)
        assertEquals(SidebarCompanionAction.OpenList, roster.action)
        assertEquals(
            listOf(
                CompanionIdentity("lightning", "cmp_a"),
                CompanionIdentity("lightning", "cmp_b"),
                CompanionIdentity("sls", "cmp_a"),
            ),
            roster.entries.map { it.identity },
        )
        assertEquals(listOf("Lightning", "Lightning", "SLS"), roster.entries.map { it.hostLabel })
        assertNotNull(roster.find("sls", "cmp_a"))
        assertEquals("SLS", roster.find("sls", "cmp_a")!!.hostLabel)
        assertEquals("Lightning", roster.find("lightning", "cmp_a")!!.hostLabel)
    }

    @Test
    fun repeatedRoutesToSameCanonicalRuntimeIdAreDeduplicatedPreferringOnlineRoute() {
        val state = DevicesState(
            devices = listOf(
                // Offline duplicate profile for runtime rt-same
                device("route-old", "Lightning (Wi-Fi)", listOf(companion("cmp_1", "Juniper")),
                    runtimeId = "rt-same", phase = "reconnecting", connectionNotice = true, connection = "offline"),
                // Online profile for the exact same daemon rt-same
                device("route-ts", "Lightning (Tailscale)", listOf(companion("cmp_1", "Juniper")),
                    runtimeId = "rt-same", phase = "ready"),
            ),
            loaded = true,
        )
        val roster = buildUnifiedCompanionRoster(state, activeHostId = "route-old")
        assertEquals(1, roster.totalCount)
        assertEquals(1, roster.accessibleCount)
        assertEquals("route-ts", roster.entries.single().hostId)
        assertEquals("Lightning (Tailscale)", roster.entries.single().hostLabel)
        assertEquals(SidebarCompanionAction.DirectOpen("route-ts", "cmp_1"), roster.action)
    }

    @Test
    fun revocationDropsCompanionsImmediatelyWithoutStaleAccess() {
        val state = DevicesState(
            devices = listOf(
                device("lightning", "Lightning", listOf(companion("cmp_1", "Juniper"))),
                device("sls", "SLS", listOf(companion("cmp_2", "Moss")), authState = "repair_required"),
                device("old", "Old Mac", listOf(companion("cmp_3", "Fern")), authState = "unpaired"),
                device("noscope", "Restricted", listOf(companion("cmp_4", "Oak")), scopes = listOf("device:read")),
            ),
            loaded = true,
        )
        val roster = buildUnifiedCompanionRoster(state, activeHostId = "sls")
        assertEquals(setOf("sls", "old", "noscope"), roster.revokedHosts)
        assertEquals(1, roster.totalCount)
        assertEquals(CompanionIdentity("lightning", "cmp_1"), roster.entries.single().identity)
        assertNull(roster.find("sls", "cmp_2"))
        // Remaining single accessible companion on Lightning opens directly, never SLS.
        assertEquals(SidebarCompanionAction.DirectOpen("lightning", "cmp_1"), roster.action)
    }

    @Test
    fun offlineHostMarksLoadedCompanionUnavailableAndDoesNotWronglyOpenCreateFlow() {
        val state = DevicesState(
            devices = listOf(
                device("sls", "SLS", listOf(companion("cmp_2", "Moss")),
                    phase = "reconnecting", connectionNotice = true, connection = "offline"),
            ),
            loaded = true,
        )
        val roster = buildUnifiedCompanionRoster(state, activeHostId = "sls")
        assertEquals(1, roster.totalCount)
        assertEquals(0, roster.accessibleCount)
        assertFalse(roster.entries.single().available)
        // Opens unified list showing offline state rather than empty/create flow.
        assertEquals(SidebarCompanionAction.OpenList, roster.action)
    }

    @Test
    fun notificationTargetsKnownCompanionDirectlyEvenWhenMultipleCompanionsExist() {
        val state = DevicesState(
            devices = listOf(
                device("lightning", "Lightning", listOf(companion("cmp_1", "Juniper", threadId = "th-1"))),
                device("sls", "SLS", listOf(companion("cmp_2", "Juniper", threadId = "th-2"))),
            ),
            loaded = true,
        )
        val roster = buildUnifiedCompanionRoster(state, activeHostId = "lightning")
        assertEquals(SidebarCompanionAction.OpenList, roster.action)

        // Direct notification with companionId resolves exact host + companion directly.
        val direct = resolveNotificationCompanionId(ThreadLink("sls", COMPANIONS_WORKSPACE_ID, "th-2", "cmp_2"), roster)
        assertEquals("cmp_2", direct)

        // Notification without companionId resolves via unified roster on non-active host too!
        val byThread = resolveNotificationCompanionId(ThreadLink("sls", COMPANIONS_WORKSPACE_ID, "th-2", null), roster)
        assertEquals("cmp_2", byThread)

        // Ordinary thread on SLS returns null (falls back to thread route, not a companion).
        assertNull(resolveNotificationCompanionId(ThreadLink("sls", "ws-1", "th-plain", null), roster))
    }

    @Test
    fun sidebarRetainsSelectedCompanionAcrossOtherHostThreadSwitchAndTransientRefresh() {
        val initial = DevicesState(
            devices = listOf(
                device("lightning", "Lightning", listOf(companion("cmp_j", "Juniper", lead = true))),
                device("richetech", "Richetech", emptyList()),
            ),
            loaded = true,
        )
        val roster1 = buildUnifiedCompanionRoster(initial, activeHostId = "lightning")
        val disp1 = resolveSidebarCompanionSelection(roster1, initial, retained = null, activeHostId = "lightning")
        assertEquals("lightning", disp1.selected?.hostId)
        assertEquals("cmp_j", disp1.selected?.entry?.id)
        assertFalse(disp1.showPicker)
        assertFalse(disp1.confirmedEmpty)
        assertEquals(SidebarCompanionAction.DirectOpen("lightning", "cmp_j"), disp1.action)

        // Switching active host to Richetech (0 companions) retains Juniper on Lightning.
        val roster2 = buildUnifiedCompanionRoster(initial, activeHostId = "richetech")
        val disp2 = resolveSidebarCompanionSelection(roster2, initial, retained = disp1.retained, activeHostId = "richetech")
        assertEquals("lightning", disp2.selected?.hostId)
        assertEquals("cmp_j", disp2.selected?.entry?.id)
        assertFalse(disp2.confirmedEmpty)
        assertFalse(disp2.showPicker)
        assertEquals(SidebarCompanionAction.DirectOpen("lightning", "cmp_j"), disp2.action)

        // Transient refresh on Lightning (loaded=false while Richetech has 0 companions) still retains Juniper!
        val refreshing = DevicesState(
            devices = listOf(
                device("lightning", "Lightning", companions = null, loaded = false),
                device("richetech", "Richetech", emptyList()),
            ),
            loaded = true,
        )
        val roster3 = buildUnifiedCompanionRoster(refreshing, activeHostId = "richetech")
        val disp3 = resolveSidebarCompanionSelection(roster3, refreshing, retained = disp2.retained, activeHostId = "richetech")
        assertEquals("lightning", disp3.selected?.hostId)
        assertEquals("cmp_j", disp3.selected?.entry?.id)
        assertFalse(disp3.confirmedEmpty)
        assertTrue(disp3.showAvatar)

        // Confirmed empty ONLY when Lightning also loads 0 companions.
        val allEmpty = DevicesState(
            devices = listOf(
                device("lightning", "Lightning", emptyList()),
                device("richetech", "Richetech", emptyList()),
            ),
            loaded = true,
        )
        val roster4 = buildUnifiedCompanionRoster(allEmpty, activeHostId = "richetech")
        val disp4 = resolveSidebarCompanionSelection(roster4, allEmpty, retained = disp3.retained, activeHostId = "richetech")
        assertNull(disp4.selected)
        assertTrue(disp4.confirmedEmpty)
        assertFalse(disp4.showPicker)
        assertEquals(SidebarCompanionAction.OpenEmptyOrCreate, disp4.action)
    }

    @Test
    fun createCompanionHomesDeduplicateFilterPermissionsAndStayPinnedOnDisconnect() {
        val online = DevicesState(
            devices = listOf(
                device("lightning", "Lightning", listOf(companion("cmp_j", "Juniper")), runtimeId = "rt-l"),
                device("lightning-dup", "Lightning LAN", listOf(companion("cmp_j", "Juniper")), runtimeId = "rt-l", phase = "reconnecting", connectionNotice = true, connection = "offline"),
                device("richetech", "Richetech", emptyList(), runtimeId = "rt-r"),
                device("readonly", "ReadOnly", emptyList(), runtimeId = "rt-ro", scopes = listOf("chat:read")),
            ),
            loaded = true,
        )
        val homes = buildCreateCompanionHomes(online, activeHostId = "lightning")
        assertEquals(listOf("lightning", "richetech"), homes.map { it.hostId })
        assertTrue(homes.all { it.canCreate })

        // Pin selection to Richetech; dropping Richetech offline keeps Richetech pinned and unavailable (never jumps to Lightning!).
        val disconnected = DevicesState(
            devices = listOf(
                device("lightning", "Lightning", listOf(companion("cmp_j", "Juniper")), runtimeId = "rt-l"),
                device("richetech", "Richetech", emptyList(), runtimeId = "rt-r", phase = "failed", connectionNotice = true, connection = "offline"),
            ),
            loaded = true,
        )
        val homesAfter = buildCreateCompanionHomes(disconnected, activeHostId = "lightning")
        val pinned = resolveSelectedCreateHome(homesAfter, selectedHostId = "richetech", selectedHostLabel = "Richetech", fallbackHostId = "lightning")
        assertNotNull(pinned)
        assertEquals("richetech", pinned!!.hostId)
        assertEquals("Richetech", pinned.label)
        assertFalse(pinned.canCreate)
        assertNotNull(pinned.unavailableReason)
    }

    @Test
    fun companionSwitcherListsAllPairedHostsMarksExactCurrentAndHandlesSingleCompanion() {
        val mossLightning = companion("cmp_m", "Moss", lead = true)
        val mossSls = companion("cmp_m2", "Moss")
        val juniperSls = companion("cmp_j", "Juniper", needsYou = 2)
        val state = DevicesState(
            devices = listOf(
                device("lightning", "Lightning", listOf(mossLightning), runtimeId = "rt-l"),
                device("sls", "SLS", listOf(mossSls, juniperSls), runtimeId = "rt-s"),
            ),
            loaded = true,
        )
        val roster = buildUnifiedCompanionRoster(state, activeHostId = "lightning")
        val items = buildCompanionSwitcherItems(
            roster = roster,
            currentHostId = "lightning",
            currentEntry = mossLightning,
            currentHostLabel = "Lightning",
        )
        assertEquals(3, items.size)
        assertEquals(listOf("lightning:cmp_m", "sls:cmp_m2", "sls:cmp_j"), items.map { "${it.hostId}:${it.companionId}" })
        assertEquals(listOf("Lightning", "SLS", "SLS"), items.map { it.subtitle })
        // Only the exact (hostId, companionId) is marked current, even with duplicate names.
        assertEquals(listOf(true, false, false), items.map { it.isCurrent })
        assertEquals(CompanionState.Waiting, items[2].avatarState)

        // Single companion still returns that companion marked current.
        val singleState = DevicesState(
            devices = listOf(device("lightning", "Lightning", listOf(mossLightning), runtimeId = "rt-l")),
            loaded = true,
        )
        val singleRoster = buildUnifiedCompanionRoster(singleState, activeHostId = "lightning")
        val singleItems = buildCompanionSwitcherItems(
            roster = singleRoster,
            currentHostId = "lightning",
            currentEntry = mossLightning,
            currentHostLabel = "Lightning",
        )
        assertEquals(1, singleItems.size)
        assertTrue(singleItems[0].isCurrent)
        assertEquals("Lightning", singleItems[0].subtitle)

        // Offline companion keeps its host label with "· Offline" and Blocked avatar state.
        val offlineState = DevicesState(
            devices = listOf(
                device("lightning", "Lightning", listOf(mossLightning), runtimeId = "rt-l"),
                device("sls", "SLS", listOf(juniperSls), runtimeId = "rt-s", phase = "reconnecting", connectionNotice = true, connection = "offline"),
            ),
            loaded = true,
        )
        val offlineRoster = buildUnifiedCompanionRoster(offlineState, activeHostId = "lightning")
        val offlineItems = buildCompanionSwitcherItems(
            roster = offlineRoster,
            currentHostId = "lightning",
            currentEntry = mossLightning,
            currentHostLabel = "Lightning",
        )
        assertEquals("SLS \u00b7 Offline", offlineItems[1].subtitle)
        assertEquals(CompanionState.Blocked, offlineItems[1].avatarState)

        // Null/empty roster still falls back to current host companion.
        val fallbackItems = buildCompanionSwitcherItems(
            roster = null,
            currentHostId = "lightning",
            currentEntry = mossLightning,
            currentHostLabel = "Lightning",
        )
        assertEquals(1, fallbackItems.size)
        assertTrue(fallbackItems[0].isCurrent)
        assertEquals("Moss", fallbackItems[0].displayName)
    }
}

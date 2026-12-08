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
}

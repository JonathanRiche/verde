package dev.verdeai.app

import dev.verdeai.core.*
import org.junit.Assert.*
import org.junit.Test

class LinkedChatRoutingTest {
    private val richetech = CompanionLinkHost("rt-r", "Richetech")

    private fun device(id: String, runtime: String?, auth: String = "paired", online: Boolean = true) = DeviceProjection(
        hostId = id, label = id, row = HostRow(SavedHost(id, id), HostView(id, id, null, runtime, null, if (online) "ready" else "failed",
            Lifecycle.foreground, auth, "ready", emptyList(), emptyList(), null, null, false, null,
            connection = if (online) "ready" else "offline", connection_notice = !online)),
        workspaces = WorkspacesView(emptyList(), false, false, null, HistoryView("", emptyList(), null, false, null)), synced = true)

    private fun resolve(host: CompanionLinkHost?, vararg devices: DeviceProjection) =
        resolveLinkedChat(host, "lightning", DevicesState(devices.toList(), loaded = true))

    private fun reason(target: LinkedChatTarget) = (target as LinkedChatTarget.Unavailable).message

    @Test fun resolvesByRuntimeIdNotSavedId() {
        val here = device("lightning", "rt-l")
        assertEquals(LinkedChatTarget.Open("lightning"), resolve(null, here))
        assertEquals(LinkedChatTarget.Open("saved-7"), resolve(richetech, here, device("saved-7", "rt-r")))
        // A label is never an identity.
        assertTrue(reason(resolve(richetech, here, device("Richetech", "rt-other"))).contains("isn't paired"))
    }

    @Test fun theSameMachineSavedTwiceUsesTheRouteThatWorks() {
        assertEquals(LinkedChatTarget.Open("b"), resolve(richetech, device("a", "rt-r", online = false), device("b", "rt-r")))
        assertEquals(LinkedChatTarget.Open("b"), resolve(richetech, device("a", "rt-r", auth = "signed_out"), device("b", "rt-r")))
    }

    @Test fun saysWhyByName() {
        assertEquals("It runs on Richetech, which isn't paired with this phone.", reason(resolve(richetech)))
        assertEquals("It runs on Richetech, which isn't paired with this phone.", reason(resolve(richetech, device("a", "rt-r", auth = "unpaired"))))
        assertEquals("It runs on Richetech, which this phone no longer has access to.", reason(resolve(richetech, device("a", "rt-r", auth = "repair_required"))))
        assertEquals("It runs on Richetech, which is offline right now.", reason(resolve(richetech, device("a", "rt-r", online = false))))
        assertEquals("It runs on another machine, which isn't paired with this phone.", reason(resolve(CompanionLinkHost("rt-x"))))
        // The daemon sometimes only knows the id; it is never shown.
        assertEquals("It runs on another machine, which isn't paired with this phone.", reason(resolve(CompanionLinkHost("rt-x", "rt-x"))))
    }

    @Test fun findsTheMachineFromLinksIndexAndCards() {
        val links = listOf(CompanionLink(workspace_id = "w", local_thread_id = "a", host = richetech), CompanionLink(workspace_id = "w", local_thread_id = "b"))
        val index = CompanionCrewIndexView(loaded = true, crew = listOf(CompanionCrewEntry("c", "w", "i", host = richetech)))
        val cards = CompanionNeedsYouView(cards = listOf(CompanionNeedsYouCard("approval", workspace_id = "w", thread_id = "n", host = richetech)))
        fun host(thread: String) = crewChatHost("w", thread, links, index, cards)
        assertEquals(listOf(richetech, null, richetech, richetech, null), listOf("a", "b", "i", "n", "unknown").map(::host))
        assertEquals("Richetech", crewRows(index, "c", null).single().where { "Workspace" })
    }

    @Test fun findsTheCompanionThatStartedARemoteChatOnItsOwnMachine() {
        val juniper = CompanionEntry("cmp", "Juniper", thread_id = "t", workspace_id = "home")
        val index = CompanionCrewIndexView(loaded = true, crew = listOf(CompanionCrewEntry("cmp", "w", "x", host = richetech)))
        val lightning = device("lightning", "rt-l").copy(companions = CompanionView(loaded = true, companions = listOf(juniper), crew = CompanionCrew()), crewIndex = index)
        val devices = listOf(lightning, device("saved-7", "rt-r"), device("sls", "rt-s"))
        assertEquals("lightning" to juniper, remoteCrewStarter(devices, "saved-7", "w", "x"))
        assertNull(remoteCrewStarter(devices, "saved-7", "w", "other"))
        assertNull(remoteCrewStarter(devices, "sls", "w", "x"))
        // The companion's own machine never claims a chat that runs elsewhere.
        assertNull(companionStartedChat(index, "w", "x"))
    }
}

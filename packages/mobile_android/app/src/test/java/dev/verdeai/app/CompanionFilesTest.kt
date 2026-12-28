package dev.verdeai.app

import dev.verdeai.core.*
import org.junit.Assert.*
import org.junit.Test

/** The rules behind the companion Files tab: which rows show, what they say and what they open. */
class CompanionFilesTest {
    private val hour = 3_600_000L
    private val now = 100 * hour
    private val attachment = "0123456789abcdef0123456789abcdef"

    private fun file(name: String, kind: String = "path", state: String = "available", by: String = "companion") = CompanionSharedFile(
        key = name, kind = kind, name = name, path = if (kind == "path") "/w/garden/$name" else "", size = 2048, shared_by = by,
        shared_at_ms = now - 2 * hour, workspace_id = COMPANIONS_WORKSPACE_ID, local_thread_id = "t", message_id = "m", state = state,
        image_index = if (kind == "image") 1 else null, attachment_id = if (kind == "attachment") attachment else "")

    private fun rows(vararg files: CompanionSharedFile, devices: List<DeviceProjection> = listOf(filesDevice("studio"))) =
        sharedFileRows(files.toList(), "studio", COMPANIONS_WORKSPACE_ID, devices)
    private fun row(file: CompanionSharedFile) = rows(file).single()

    @Test fun filesSitsDirectlyAfterActivity() {
        val entries = CompanionTab.entries
        assertEquals(entries.indexOf(CompanionTab.Activity) + 1, entries.indexOf(CompanionTab.Files))
        assertEquals("Files", CompanionTab.Files.label)
    }

    @Test fun rowsKeepTheHostsOrder() {
        assertEquals(listOf("z.md", "a.png", "m.pdf"), rows(file("z.md"), file("a.png", "image"), file("m.pdf")).map { it.file.name })
    }

    @Test fun theSecondLineLeavesOutWhatIsUnknown() {
        fun line(file: CompanionSharedFile) = sharedFileDetail(row(file), "Hazel", now)
        assertEquals("Hazel · PNG · 2 KB · 2 h ago", line(file("bed.png")))
        assertEquals("You · PDF · 2 KB · 2 h ago", line(file("plan.pdf", by = "user")))
        assertEquals("Wren · MD · 2 KB · 2 h ago", line(file("a.md", by = "other").copy(sender_name = "Wren")))
        assertEquals("MD · 2 h ago · Earlier conversation", line(file("a.md", by = "other").copy(size = null, earlier = true)))
        assertEquals("Hazel", line(file("LICENSE").copy(size = null, shared_at_ms = null)))
        assertEquals("Hazel · No longer available", line(file("gone.md", state = "missing").copy(earlier = true)))
    }

    @Test fun screenReadersHearTypeSenderAndTime() {
        fun label(file: CompanionSharedFile) = sharedFileLabel(row(file), "Hazel", now)
        assertEquals("Image x.png, from Hazel, 2 hours ago", label(file("x.png")))
        assertEquals("Video x.mp4, from you, 1 hour ago", label(file("x.mp4", by = "user").copy(shared_at_ms = now - hour)))
        assertEquals("File x.md, 2 hours ago, earlier conversation", label(file("x.md", by = "other").copy(earlier = true)))
        assertEquals("Image x.png, from Hazel, no longer available", label(file("x.png", state = "missing")))
        assertEquals("just now", spokenAgo(now, now)); assertEquals("1 minute ago", spokenAgo(now - 60_000, now)); assertEquals("3 days ago", spokenAgo(now - 75 * hour, now))
    }

    @Test fun eachKindOpensWhatTheChatOpens() {
        assertEquals(SharedFileOpen.Viewer(MediaTarget("studio", "garden", "/w/garden/a.md", true)), row(file("a.md")).open)
        assertEquals(SharedFileOpen.Picture(AttachmentTarget(COMPANIONS_WORKSPACE_ID, "t", "m", 1)), row(file("p.png", "image")).open)
        assertEquals(SharedFileOpen.Viewer(MediaTarget("studio", COMPANIONS_WORKSPACE_ID,
            "verde-attachment:$COMPANIONS_WORKSPACE_ID/t/$attachment/trip.mp4", true)), row(file("trip.mp4", "attachment").copy(mime = "video/mp4")).open)
        // The chat has no viewer for other attachments, and a file that is gone opens nothing.
        assertNull(row(file("a.pdf", "attachment").copy(mime = "application/pdf")).open)
        assertNull(row(file("a.md", state = "missing")).open)
        // Outside every known workspace it still opens on its own host.
        val own = file("clip.mp4").copy(path = "/data/companions/hazel/clip.mp4")
        assertEquals(SharedFileOpen.Viewer(MediaTarget("studio", COMPANIONS_WORKSPACE_ID, own.path, true)), row(own).open)
    }

    @Test fun anAvailablePathOpensOnItsOwnHostEvenWhenAnotherDeviceHasIt() {
        val open = rows(file("a.md"), devices = listOf(filesDevice("lab"), filesDevice("studio"))).single().open
        assertEquals("studio", (open as SharedFileOpen.Viewer).target.hostId)
    }

    @Test fun elsewhereShowsOnlyWhenAnotherPairedDeviceHasThePath() {
        val file = file("a.md", state = "elsewhere")
        assertTrue(rows(file).isEmpty())
        assertTrue(rows(file, devices = listOf(filesDevice("studio"), filesDevice("lab", root = "/other"))).isEmpty())
        assertTrue(rows(file("p.png", "image", "elsewhere"), devices = listOf(filesDevice("studio"), filesDevice("lab"))).isEmpty())
        val one = rows(file, devices = listOf(filesDevice("studio"), filesDevice("lab"))).single()
        assertEquals(SharedFileOpen.Viewer(MediaTarget("lab", "garden", "/w/garden/a.md", true)), one.open)
        val several = rows(file, devices = listOf(filesDevice("studio"), filesDevice("lab"), filesDevice("shed"))).single()
        assertEquals(SharedFileOpen.Ask(FileCitation("/w/garden/a.md")), several.open)
    }

    @Test fun theNextPageIsDueNearTheEndOrWithNothingToScroll() {
        assertTrue(isNearFilesEnd(lastVisible = -1, shown = 0))
        assertTrue(isNearFilesEnd(lastVisible = 38, shown = 40))
        assertFalse(isNearFilesEnd(lastVisible = 9, shown = 40))
        // A page that just arrived isn't laid out yet: the old end is no longer the end.
        assertFalse(isNearFilesEnd(lastVisible = 39, shown = 80))
    }

    @Test fun wordsMatchTheOtherClients() {
        assertEquals(listOf("All", "From Hazel", "From you"), FilesFilter.entries.map { it.label("Hazel") })
        assertEquals(listOf("", "companion", "user"), FilesFilter.entries.map { it.wire })
        assertEquals("No files yet" to "Files and media shared in this chat show up here.", FilesFilter.All.empty("Hazel"))
        assertEquals("Nothing from Hazel yet", FilesFilter.Companion.empty("Hazel").first)
        assertEquals("Nothing from you yet", FilesFilter.User.empty("Hazel").first)
        assertEquals("Update Verde on this machine to see shared files.", filesErrorText("unsupported"))
    }
}

/** A paired device that serves one workspace, `garden`, at [root]. */
internal fun filesDevice(id: String, root: String = "/w/garden", phase: String = "ready"): DeviceProjection {
    val view = HostView(host_id = id, label = id, https_url = "https://$id.example", runtime_id = "rt-$id", instance_id = "inst-$id", phase = phase,
        lifecycle = Lifecycle.foreground, auth_state = "paired", sync_state = "ready", capabilities = emptyList(),
        scopes = listOf("chat:read", "repository:read", "chat:write"), retry_at_ms = null, trust_proposal = null, update_required = false, error = null)
    val garden = Workspace(workspace_id = "garden", label = "Garden", path = root, open = true, panes = emptyList(), threads = emptyList())
    return DeviceProjection(id, id.replaceFirstChar(Char::uppercase), HostRow(SavedHost(id, id), view),
        WorkspacesView(listOf(garden), false, false, null, HistoryView("", emptyList(), null, false, null)), synced = true)
}

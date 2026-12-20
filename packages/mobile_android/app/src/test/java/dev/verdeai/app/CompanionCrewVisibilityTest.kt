package dev.verdeai.app

import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import dev.verdeai.core.CompanionAvatarRing
import dev.verdeai.core.CompanionCrew
import dev.verdeai.core.CompanionCrewEntry
import dev.verdeai.core.CompanionCrewIndexView
import dev.verdeai.core.CompanionCrewSummary
import dev.verdeai.core.CompanionCrewSummaryEntry
import dev.verdeai.core.CompanionEntry
import dev.verdeai.core.CompanionLink
import dev.verdeai.core.CompanionLook
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** Robolectric and unit tests for Companion Crew Visibility (crew strip + avatar ring). */
@OptIn(ExperimentalTestApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w411dp-h900dp")
class CompanionCrewVisibilityTest {
    @get:Rule val compose = createComposeRule()

    private fun companion(id: String, name: String) = CompanionEntry(
        id = id,
        name = name,
        look = CompanionLook.cubby,
        workspace_id = COMPANIONS_WORKSPACE_ID,
        thread_id = "th-$id",
    )

    private fun sampleCrew(nowMs: Long): CompanionCrew = CompanionCrew(
        workspace_id = COMPANIONS_WORKSPACE_ID,
        thread_id = "th-moss",
        loaded = true,
        links = listOf(
            CompanionLink(
                link_id = "l-needs",
                workspace_id = "ws-app",
                local_thread_id = "th-needs",
                title = "Approve deploy",
                provider = "claude",
                status = "waiting_approval",
                status_label = "Needs you",
                needs_you = true,
                started_at_ms = nowMs - 65_000L,
                updated_at_ms = nowMs - 5_000L,
            ),
            CompanionLink(
                link_id = "l-run-1",
                workspace_id = "ws-app",
                local_thread_id = "th-run-1",
                title = "Refactor auth",
                provider = "codex",
                status = "running",
                status_label = "Working",
                started_at_ms = nowMs - 125_000L,
                updated_at_ms = nowMs - 2_000L,
            ),
            CompanionLink(
                link_id = "l-blocked",
                workspace_id = "ws-web",
                local_thread_id = "th-blocked",
                title = "Fix CI pipeline",
                provider = "antigravity",
                status = "blocked",
                status_label = "Blocked",
                started_at_ms = nowMs - 180_000L,
                updated_at_ms = nowMs - 10_000L,
            ),
            CompanionLink(
                link_id = "l-run-2",
                workspace_id = "ws-web",
                local_thread_id = "th-run-2",
                title = "Update docs",
                provider = "claude",
                status = "running",
                status_label = "Working",
                started_at_ms = nowMs - 30_000L,
                updated_at_ms = nowMs - 1_000L,
            ),
            CompanionLink(
                link_id = "l-run-3",
                workspace_id = "ws-web",
                local_thread_id = "th-run-3",
                title = "Audit deps",
                provider = "codex",
                status = "running",
                status_label = "Working",
                started_at_ms = nowMs - 15_000L,
                updated_at_ms = nowMs - 1_000L,
            ),
            CompanionLink(
                link_id = "l-done",
                workspace_id = "ws-app",
                local_thread_id = "th-done",
                title = "Clean logs",
                provider = "claude",
                status = "completed",
                status_label = "Done",
                started_at_ms = nowMs - 600_000L,
                updated_at_ms = nowMs - 300_000L,
            ),
        ),
        summary = CompanionCrewSummary(
            working_count = 3,
            needs_you_count = 1,
            blocked_count = 1,
            done_count = 1,
            active_count = 5,
            avatar_ring = CompanionAvatarRing.`needs_you`,
            label = "4 crews working \u00b7 1 needs you",
        ),
    )

    @Test
    fun crewStripShowsWhenActiveAndCollapsesAwayWhenIdle() {
        val nowMs = 1_700_000_000_000L
        var crew by mutableStateOf(sampleCrew(nowMs))
        compose.setContent {
            VerdeTheme {
                CompositionLocalProvider(LocalUiClock provides UiClock(now = { nowMs }, ticking = false)) {
                    CompanionCrewStrip(crew = crew, onOpenChat = { _, _ -> })
                }
            }
        }

        compose.onNodeWithTag(CREW_STRIP_BAR).assertIsDisplayed()
        compose.onNodeWithTag(CREW_STRIP_TITLE, useUnmergedTree = true)
            .assertTextEquals("4 crews working \u00b7 1 needs you")
        // 5 active links -> 3 avatars + "+2" overflow indicator.
        compose.onNodeWithText("+2", useUnmergedTree = true).assertExists()

        // Collapses away entirely when active_count == 0.
        crew = crew.copy(
            links = crew.links.filter { it.status == "completed" },
            summary = CompanionCrewSummary(done_count = 1, active_count = 0, avatar_ring = CompanionAvatarRing.`none`, label = ""),
        )
        compose.waitForIdle()
        compose.onNodeWithTag(CREW_STRIP_BAR).assertDoesNotExist()
        compose.onNodeWithTag(CREW_STRIP_LIST).assertDoesNotExist()
    }

    @Test
    fun crewStripExpandsShowsStatusesElapsedTimeAndOpensChatOnTap() {
        val nowMs = 1_700_000_000_000L
        val crew = sampleCrew(nowMs)
        var opened: Pair<String, String>? = null
        compose.setContent {
            VerdeTheme {
                CompositionLocalProvider(LocalUiClock provides UiClock(now = { nowMs }, ticking = false)) {
                    CompanionCrewStrip(
                        crew = crew,
                        onOpenChat = { ws, thread -> opened = ws to thread },
                        workspaceLabels = mapOf("ws-app" to "Verde App", "ws-web" to "Verde Web"),
                    )
                }
            }
        }

        // Initially collapsed.
        compose.onNodeWithTag(CREW_STRIP_LIST).assertDoesNotExist()

        // Tap strip to expand.
        compose.onNodeWithTag(CREW_STRIP_BAR).performClick()
        compose.onNodeWithTag(CREW_STRIP_LIST).assertIsDisplayed()

        // Verify crew names, status pills, and elapsed / relative times.
        compose.onNodeWithTag("crew-strip-row-l-needs").assertExists()
        compose.onNodeWithTag("crew-strip-status-l-needs", useUnmergedTree = true).assertTextEquals("Needs you")
        compose.onNodeWithTag("crew-strip-time-l-needs", useUnmergedTree = true).assertTextEquals("1:05")

        compose.onNodeWithTag("crew-strip-row-l-blocked").assertExists()
        compose.onNodeWithTag("crew-strip-status-l-blocked", useUnmergedTree = true).assertTextEquals("Blocked")
        compose.onNodeWithTag("crew-strip-time-l-blocked", useUnmergedTree = true).assertTextEquals("3:00")

        compose.onNodeWithTag(CREW_STRIP_LIST).performScrollToNode(hasTestTag("crew-strip-row-l-run-1"))
        compose.onNodeWithTag("crew-strip-row-l-run-1").assertExists()
        compose.onNodeWithTag("crew-strip-status-l-run-1", useUnmergedTree = true).assertTextEquals("Working")
        compose.onNodeWithTag("crew-strip-time-l-run-1", useUnmergedTree = true).assertTextEquals("2:05")

        // Scroll to the done row to verify done status and agoLabel fallback.
        compose.onNodeWithTag(CREW_STRIP_LIST).performScrollToNode(hasTestTag("crew-strip-row-l-done"))
        compose.onNodeWithTag("crew-strip-status-l-done", useUnmergedTree = true).assertTextEquals("Done")
        compose.onNodeWithTag("crew-strip-time-l-done", useUnmergedTree = true).assertTextEquals("5 min ago")

        // Tap a crew row to open its chat.
        compose.onNodeWithTag(CREW_STRIP_LIST).performScrollToNode(hasTestTag("crew-strip-row-l-needs"))
        compose.onNodeWithTag("crew-strip-row-l-needs").performClick()
        assertEquals("ws-app" to "th-needs", opened)
        // Collapses after selecting a crew chat.
        compose.onNodeWithTag(CREW_STRIP_LIST).assertDoesNotExist()
    }

    @Test
    fun crewStripSupportsKeyboardExpandAndEscapeCollapse() {
        val nowMs = 1_700_000_000_000L
        val crew = sampleCrew(nowMs)
        compose.setContent {
            VerdeTheme {
                CompositionLocalProvider(LocalUiClock provides UiClock(now = { nowMs }, ticking = false)) {
                    CompanionCrewStrip(crew = crew, onOpenChat = { _, _ -> })
                }
            }
        }

        val strip = compose.onNodeWithTag(CREW_STRIP_BAR)
        strip.performSemanticsAction(SemanticsActions.RequestFocus) { it() }
        strip.assertIsFocused()
        compose.onRoot().performKeyInput { pressKey(Key.Spacebar) }
        compose.onNodeWithTag(CREW_STRIP_LIST).assertIsDisplayed()

        // Escape collapses the expanded crew list.
        compose.onRoot().performKeyInput { pressKey(Key.Escape) }
        compose.onNodeWithTag(CREW_STRIP_LIST).assertDoesNotExist()
    }

    @Test
    fun avatarRingRendersStatesInHeaderAndSidebar() {
        val moss = companion("cmp_m", "Moss")
        var ring by mutableStateOf(CompanionAvatarRing.`none`)
        compose.setContent {
            VerdeTheme {
                androidx.compose.foundation.layout.Column {
                    CompanionHeaderSwitcher(
                        entry = moss,
                        pose = CompanionState.Idle,
                        hostLabel = "Lightning",
                        showHostLabel = false,
                        switcherItems = emptyList(),
                        addEnabled = false,
                        onSelect = {},
                        onAddNew = {},
                        avatarRing = ring,
                    )
                    CompanionHeaderButton(
                        CompanionDockState(
                            name = "Moss",
                            character = moss.avatar,
                            pose = CompanionState.Idle,
                            count = 0,
                            running = false,
                            chip = BubbleChip(null) {},
                            talk = null,
                            live = null,
                            opened = false,
                            onToggle = {},
                            avatarRing = ring,
                        ),
                    )
                }
            }
        }

        // none: no crew ring in header or sidebar.
        compose.onNodeWithTag(COMPANION_HEADER_RING_WORKING, useUnmergedTree = true).assertDoesNotExist()
        compose.onNodeWithTag(COMPANION_HEADER_RING_NEEDS_YOU, useUnmergedTree = true).assertDoesNotExist()
        compose.onNodeWithTag(COMPANION_SIDEBAR_RING_WORKING, useUnmergedTree = true).assertDoesNotExist()
        compose.onNodeWithTag(COMPANION_SIDEBAR_RING_NEEDS_YOU, useUnmergedTree = true).assertDoesNotExist()
        compose.onNodeWithTag(COMPANION_HEADER)
            .assert(SemanticsMatcher.expectValue(SemanticsProperties.StateDescription, "Ready"))

        // working: subtle animated accent ring in both header and sidebar.
        ring = CompanionAvatarRing.`working`
        compose.waitForIdle()
        compose.onNodeWithTag(COMPANION_HEADER_RING_WORKING, useUnmergedTree = true).assertExists()
        compose.onNodeWithTag(COMPANION_HEADER_RING_NEEDS_YOU, useUnmergedTree = true).assertDoesNotExist()
        compose.onNodeWithTag(COMPANION_SIDEBAR_RING_WORKING, useUnmergedTree = true).assertExists()
        compose.onNodeWithTag(COMPANION_SIDEBAR_RING_NEEDS_YOU, useUnmergedTree = true).assertDoesNotExist()
        compose.onNodeWithTag(COMPANION_HEADER)
            .assert(SemanticsMatcher.expectValue(SemanticsProperties.StateDescription, "Working"))

        // needs_you: orange warning ring in both header and sidebar.
        ring = CompanionAvatarRing.`needs_you`
        compose.waitForIdle()
        compose.onNodeWithTag(COMPANION_HEADER_RING_NEEDS_YOU, useUnmergedTree = true).assertExists()
        compose.onNodeWithTag(COMPANION_HEADER_RING_WORKING, useUnmergedTree = true).assertDoesNotExist()
        compose.onNodeWithTag(COMPANION_SIDEBAR_RING_NEEDS_YOU, useUnmergedTree = true).assertExists()
        compose.onNodeWithTag(COMPANION_SIDEBAR_RING_WORKING, useUnmergedTree = true).assertDoesNotExist()
        compose.onNodeWithTag(COMPANION_HEADER)
            .assert(SemanticsMatcher.expectValue(SemanticsProperties.StateDescription, "Needs you"))
    }

    @Test
    fun avatarRingAndCrewResolutionUsesActiveCrewAndCrewIndexSummaries() {
        val moss = companion("cmp_m", "Moss")
        val juniper = companion("cmp_j", "Juniper")
        val activeCrew = CompanionCrew(
            workspace_id = COMPANIONS_WORKSPACE_ID,
            thread_id = moss.thread_id,
            loaded = true,
            summary = CompanionCrewSummary(
                working_count = 2,
                active_count = 2,
                avatar_ring = CompanionAvatarRing.`working`,
                label = "2 crews working",
            ),
        )
        val index = CompanionCrewIndexView(
            loaded = true,
            crew = listOf(
                CompanionCrewEntry(
                    companion_id = juniper.id,
                    workspace_id = "ws-1",
                    thread_id = "th-child-j",
                    title = "Review PR",
                    provider = "claude",
                    status = "waiting_approval",
                    status_label = "Needs you",
                    attention = "needs_you",
                    needs_you = true,
                    started_at_ms = 1_000L,
                    updated_at_ms = 2_000L,
                ),
            ),
            summaries = listOf(
                CompanionCrewSummaryEntry(
                    companion_id = moss.id,
                    summary = CompanionCrewSummary(working_count = 2, active_count = 2, avatar_ring = CompanionAvatarRing.`working`, label = "2 crews working"),
                ),
                CompanionCrewSummaryEntry(
                    companion_id = juniper.id,
                    summary = CompanionCrewSummary(needs_you_count = 1, active_count = 1, avatar_ring = CompanionAvatarRing.`needs_you`, label = "1 crew needs you"),
                ),
            ),
        )

        assertEquals(
            CompanionAvatarRing.`working`,
            companionAvatarRing(moss.id, moss.workspace_id, moss.thread_id, activeCrew, index),
        )
        assertEquals(
            CompanionAvatarRing.`needs_you`,
            companionAvatarRing(juniper.id, juniper.workspace_id, juniper.thread_id, activeCrew, index),
        )
        assertEquals(
            CompanionAvatarRing.`none`,
            companionAvatarRing("cmp_idle", COMPANIONS_WORKSPACE_ID, "th-idle", activeCrew, index),
        )

        val juniperCrew = companionCrewFor(juniper, activeCrew, index)
        assertEquals(1L, juniperCrew?.summary?.active_count)
        assertEquals("1 crew needs you", juniperCrew?.summary?.label)
        assertEquals(1, juniperCrew?.links?.size)

        val switcherItems = buildCompanionSwitcherItems(
            roster = null,
            currentHostId = "h1",
            currentEntry = moss,
            currentHostLabel = "Lightning",
            fallbackCompanions = listOf(moss, juniper),
            activeCrew = activeCrew,
            crewIndex = index,
        )
        assertEquals(CompanionAvatarRing.`working`, switcherItems.first { it.companionId == moss.id }.avatarRing)
        assertEquals(CompanionAvatarRing.`needs_you`, switcherItems.first { it.companionId == juniper.id }.avatarRing)
    }

    @Test
    fun crewCopyHasZeroEmDashes() {
        val summaries = listOf(
            CompanionCrewSummary(working_count = 1, active_count = 1),
            CompanionCrewSummary(working_count = 3, blocked_count = 1, needs_you_count = 1, active_count = 5),
            CompanionCrewSummary(needs_you_count = 2, active_count = 2),
            CompanionCrewSummary(active_count = 0),
        )
        summaries.forEach { summary ->
            assertFalse(crewSummaryLabel(summary).contains('\u2014'))
        }
        val statuses = listOf("running", "sending", "accepted", "waiting_approval", "blocked", "completed", "failed", "aborted", "interrupted", "idle")
        statuses.forEach { status ->
            val label = crewLinkStatusLabel(CompanionLink(status = status))
            assertFalse(label.contains('\u2014'))
        }
    }
}

package dev.verdeai.app

import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import dev.verdeai.core.CompanionEntry
import dev.verdeai.core.CompanionLook
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** Robolectric UI tests for the companion chat header switcher dropdown. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w411dp-h900dp")
class CompanionSwitcherTest {
    @get:Rule val compose = createComposeRule()

    private fun companion(id: String, name: String, lead: Boolean = false) = CompanionEntry(
        id = id,
        name = name,
        look = CompanionLook.cubby,
        workspace_id = COMPANIONS_WORKSPACE_ID,
        thread_id = "th-$id",
        lead = lead,
    )

    @Test
    fun dropdownListsPairedHostCompanionsMarksCurrentSwitchesAndAddsNew() {
        val moss = companion("cmp_m", "Moss", lead = true)
        val juniper = companion("cmp_j", "Juniper")
        val items = listOf(
            CompanionSwitcherItem("h1", "cmp_m", "Moss", true, "Lightning", moss.avatar, true, true, CompanionState.Idle),
            CompanionSwitcherItem("h2", "cmp_j", "Juniper", false, "SLS", juniper.avatar, true, false, CompanionState.Idle),
        )
        var selected: Pair<String, String>? = null
        var added = 0
        compose.setContent {
            VerdeTheme {
                CompanionHeaderSwitcher(
                    entry = moss,
                    pose = CompanionState.Idle,
                    hostLabel = "Lightning",
                    showHostLabel = true,
                    switcherItems = items,
                    addEnabled = true,
                    onSelect = { selected = it.hostId to it.companionId },
                    onAddNew = { added++ },
                )
            }
        }

        compose.onNodeWithTag("companion-switcher-chevron", useUnmergedTree = true).assertExists()
        compose.onNodeWithTag("companion-switcher-trigger").performClick()
        compose.onNodeWithTag("companion-switcher-menu").assertExists()
        compose.onNodeWithTag("companion-switcher-item-h1-cmp_m").assertExists()
        compose.onNodeWithTag("companion-switcher-item-h2-cmp_j").assertExists()
        compose.onNodeWithContentDescription("Current companion", useUnmergedTree = true).assertExists()
        compose.onNodeWithTag("companion-switcher-add").assertExists()

        // Tap another companion to switch.
        compose.onNodeWithTag("companion-switcher-item-h2-cmp_j").performClick()
        assertEquals("h2" to "cmp_j", selected)

        // Re-open and tap "Add new companion".
        compose.onNodeWithTag("companion-switcher-trigger").performClick()
        compose.onNodeWithTag("companion-switcher-add").performClick()
        assertEquals(1, added)
    }

    @Test
    fun singleCompanionStillOpensDropdownWithCurrentAndAddNew() {
        val moss = companion("cmp_m", "Moss")
        val items = listOf(
            CompanionSwitcherItem("h1", "cmp_m", "Moss", false, "Lightning", moss.avatar, true, true, CompanionState.Idle),
        )
        var added = 0
        compose.setContent {
            VerdeTheme {
                CompanionHeaderSwitcher(
                    entry = moss,
                    pose = CompanionState.Idle,
                    hostLabel = "Lightning",
                    showHostLabel = false,
                    switcherItems = items,
                    addEnabled = true,
                    onSelect = {},
                    onAddNew = { added++ },
                )
            }
        }

        compose.onNodeWithTag("companion-switcher-trigger").performClick()
        compose.onNodeWithTag("companion-switcher-menu").assertExists()
        compose.onNodeWithTag("companion-switcher-item-h1-cmp_m").assertExists()
        compose.onNodeWithTag("companion-switcher-add").performClick()
        assertEquals(1, added)
    }

    @Test
    fun sidebarAvatarOpensCurrentDirectlyKeepsBadgeAndChevronOpensSwitcherWithSettingsAndAdd() {
        val moss = companion("cmp_m", "Moss", lead = true)
        val juniper = companion("cmp_j", "Juniper")
        val items = listOf(
            CompanionSwitcherItem("h1", "cmp_m", "Moss", true, "Lightning", moss.avatar, true, true, CompanionState.Idle),
            CompanionSwitcherItem("h2", "cmp_j", "Juniper", false, "SLS", juniper.avatar, true, false, CompanionState.Idle),
        )
        var openedDirect = 0
        var switchedTo: Pair<String, String>? = null
        var openedSettings = 0
        var added = 0
        val dockState = CompanionDockState(
            name = "Moss",
            character = moss.avatar,
            pose = CompanionState.Waiting,
            count = 3,
            running = false,
            chip = BubbleChip(null) {},
            talk = null,
            live = null,
            opened = false,
            onToggle = { openedDirect++ },
            switcher = SidebarCompanionSwitcher(
                items = items,
                canAdd = true,
                onSelect = { h, id -> switchedTo = h to id },
                onAddNew = { added++ },
                onSettings = { openedSettings++ },
            ),
        )
        compose.setContent {
            VerdeTheme {
                androidx.compose.foundation.layout.Row {
                    CompanionHeaderButton(dockState)
                    dockState.switcher?.let { SidebarCompanionChevron(it) }
                }
            }
        }

        // Badge stays on the avatar and tapping the avatar opens the current companion directly.
        compose.onNodeWithTag(COMPANION_HEADER)
            .assertContentDescriptionEquals("Moss, 3 things need you")
            .performClick()
        compose.waitForIdle()
        assertEquals(1, openedDirect)

        // Tapping the chevron opens the companion switcher with all hosts, current mark, settings, and Add new companion.
        compose.onNodeWithTag(SIDEBAR_COMPANION_SWITCHER).performClick()
        compose.onNodeWithTag("companion-switcher-menu").assertExists()
        compose.onNodeWithTag("companion-switcher-item-h1-cmp_m").assertExists()
        compose.onNodeWithContentDescription("Current companion", useUnmergedTree = true).assertExists()
        compose.onNodeWithTag("companion-switcher-settings").assertExists()
        compose.onNodeWithTag("companion-switcher-add").assertExists()

        // Selecting another companion switches to it.
        compose.onNodeWithTag("companion-switcher-item-h2-cmp_j").performClick()
        assertEquals("h2" to "cmp_j", switchedTo)

        // Settings is reachable from the switcher.
        compose.onNodeWithTag(SIDEBAR_COMPANION_SWITCHER).performClick()
        compose.onNodeWithTag("companion-switcher-settings").performClick()
        assertEquals(1, openedSettings)

        // Add new companion is reachable at the end of the switcher.
        compose.onNodeWithTag(SIDEBAR_COMPANION_SWITCHER).performClick()
        compose.onNodeWithTag("companion-switcher-add").performClick()
        assertEquals(1, added)
    }
}

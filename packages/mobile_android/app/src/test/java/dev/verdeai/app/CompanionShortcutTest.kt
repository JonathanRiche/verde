package dev.verdeai.app

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.requiredWidth
import androidx.compose.runtime.getValue
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.unit.dp
import androidx.test.core.app.ApplicationProvider
import dev.verdeai.core.Workspace
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** The always-available ways to the companions: the drawer's Companions row, Home's card, and their pref. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w411dp-h900dp")
class CompanionShortcutTest {
    @get:Rule val compose = createComposeRule()

    private fun shortcut(count: Int, needs: Int = 0, onOpen: () -> Unit = {}) = CompanionShortcut(count, needs, AvatarSpec(), onOpen)

    @Test fun shortcutsPrefDefaultsOnAndPersists() {
        val context = ApplicationProvider.getApplicationContext<android.content.Context>()
        context.getSharedPreferences("appearance", android.content.Context.MODE_PRIVATE).edit().clear().commit()
        val settings = AppearanceSettings(context)
        assertTrue(settings.companionShortcuts)
        assertTrue(settings.companionMatchTheme)
        assertFalse(settings.companionReduceMotion)
        settings.chooseCompanionShortcuts(false)
        assertFalse(AppearanceSettings(context).companionShortcuts)
        assertEquals(false, context.getSharedPreferences("appearance", 0).getBoolean(AppearanceSettings.COMPANION_SHORTCUTS, true))
    }

    @Test fun visibilityFollowsThePrefAndAvailability() {
        assertTrue(companionShortcutVisible(prefOn = true, available = true))
        assertFalse(companionShortcutVisible(prefOn = false, available = true))
        assertFalse(companionShortcutVisible(prefOn = true, available = false))
        // Home's card: only with zero companions.
        assertTrue(homeCompanionCardVisible(shortcut(0)))
        assertFalse(homeCompanionCardVisible(shortcut(1)))
        assertFalse(homeCompanionCardVisible(null))
        assertEquals("Companions, create your first companion", companionShortcutLabel(shortcut(0)))
        assertEquals("Companions, 2 need you", companionShortcutLabel(shortcut(2, needs = 2)))
        assertEquals("Companions", companionShortcutLabel(shortcut(2)))
    }

    @Test fun theCompanionsRowStandsForTheCompanionsWorkspace() {
        fun ws(id: String, label: String) = Workspace(id, label, "/$id", true, emptyList(), emptyList())
        val all = listOf(ws("w1", "verde"), ws(COMPANIONS_WORKSPACE_ID, "Companions"))
        assertEquals(listOf("w1"), withoutCompanionsWorkspace(all, companionsRow = true).map { it.workspace_id })
        assertEquals(all, withoutCompanionsWorkspace(all, companionsRow = false))
    }

    @Test fun drawerShowsTheCompanionsRowWithZeroCompanionsAndOpensIt() {
        var opened = 0
        var shown by androidx.compose.runtime.mutableStateOf<CompanionShortcut?>(shortcut(0) { opened++ })
        compose.setContent {
            VerdeTheme {
                Box(Modifier.requiredWidth(320.dp)) {
                    WorkspaceDrawer(BrowseState(), Routes.HOME, visible = true, onClose = {}, onTab = {}, onThread = { _, _ -> },
                        onHistory = {}, scope = null, onScope = {}, onNewChat = {}, persistent = true, companions = shown)
                }
            }
        }
        compose.onNodeWithTag(DRAWER_COMPANIONS).assertIsDisplayed()
            .assertContentDescriptionEquals("Companions, create your first companion").assertHasClickAction()
            .performClick()
        assertEquals(1, opened)
        // Hidden by the pref (the shell passes null).
        shown = null
        compose.waitForIdle()
        compose.onNodeWithTag(DRAWER_COMPANIONS).assertDoesNotExist()
    }
}

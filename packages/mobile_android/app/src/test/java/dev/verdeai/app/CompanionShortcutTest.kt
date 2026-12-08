package dev.verdeai.app

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.requiredWidth
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.getValue
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.unit.dp
import androidx.test.core.app.ApplicationProvider
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** Android/Compose tests for the drawer's Companions row, appearance toggles, and persisted prefs. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w411dp-h900dp")
class CompanionShortcutTest {
    @get:Rule val compose = createComposeRule()

    private fun shortcut(count: Int, needs: Int = 0, status: CompanionsStatus = CompanionsStatus.Ready, onOpen: () -> Unit = {}) =
        CompanionShortcut(count, needs, AvatarSpec(), onOpen, status)

    @Test fun shortcutsPrefDefaultsOnAndPersists() {
        val context = ApplicationProvider.getApplicationContext<android.content.Context>()
        context.getSharedPreferences("appearance", android.content.Context.MODE_PRIVATE).edit().clear().commit()
        val settings = AppearanceSettings(context)
        assertTrue(settings.companionShortcuts)
        assertTrue(settings.companionMatchTheme)
        assertFalse(settings.companionReduceMotion)
        assertFalse(settings.companionHeaderScope) // R3/R4: off by default
        settings.chooseCompanionShortcuts(false)
        assertFalse(AppearanceSettings(context).companionShortcuts)
        assertEquals(false, context.getSharedPreferences("appearance", 0).getBoolean(AppearanceSettings.COMPANION_SHORTCUTS, true))
    }

    @Test fun drawerShowsTheRowBeforeLoadingAndWhenUnsupportedAndOpensIt() {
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
        // An outdated host: still there, saying why, and still opens the sheet.
        shown = shortcut(0, status = CompanionsStatus.Unsupported) { opened++ }
        compose.onNodeWithTag(DRAWER_COMPANIONS).assertContentDescriptionEquals("Companions, $COMPANIONS_UPDATE_TEXT").performClick()
        assertEquals(2, opened)
        shown = shortcut(0, status = CompanionsStatus.Loading)
        compose.onNodeWithTag(DRAWER_COMPANIONS).assertContentDescriptionEquals("Companions, Loading…")
        // Hidden by the pref (the shell passes null).
        shown = null
        compose.waitForIdle()
        compose.onNodeWithTag(DRAWER_COMPANIONS).assertDoesNotExist()
    }

    @Test fun appearanceSettingsListTheCompanionTogglesInOrder() {
        compose.setContent {
            VerdeTheme {
                Column(Modifier.verticalScroll(rememberScrollState())) { AppearanceSettingsSection() }
            }
        }
        val tags = listOf("companion-shortcuts", "companion-bubble-setting", "companion-header-scope", "companion-match-theme", "companion-reduce-motion")
        val tops = tags.map { compose.onNodeWithTag(it).assertExists().fetchSemanticsNode().boundsInRoot.top }
        assertEquals(tops.sorted(), tops)
        compose.onNodeWithTag("companion-shortcuts").assert(SemanticsMatcher.expectValue(
            androidx.compose.ui.semantics.SemanticsProperties.ToggleableState, androidx.compose.ui.state.ToggleableState.On))
    }
}

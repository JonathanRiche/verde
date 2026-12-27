package dev.verdeai.app

import androidx.compose.runtime.*
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import dev.verdeai.core.*
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class NewChatPickerTest {
    @get:Rule val compose = createComposeRule()
    @Test fun effectiveDefaultIsMarkedAndSelectionFollowsAnExplicitChoice() {
        val catalogs = ChatCatalogs(models = listOf(ChatChoice("default", "Default"), ChatChoice("opus", "Opus 5.5"),
            ChatChoice("sonnet", "Sonnet 5.5")), default_model_label = "Opus 5.5")
        compose.setContent {
            var selected by remember { mutableStateOf<String?>(null) }
            VerdeTheme {
                Picker("Model", modelValueLabel(catalogs, ChatSelection(model = selected)), newChatModelChoices(catalogs, selected), true,
                    selectedId = modelCurrent(catalogs, selected)) { selected = it }
            }
        }
        compose.onNodeWithContentDescription("Model: Opus 5.5. Change").performClick()
        compose.onNodeWithText("Opus 5.5 (default)").assertIsSelected()
        compose.onNodeWithText("Opus 5.5", substring = false).assertDoesNotExist()
        compose.onNodeWithText("Sonnet 5.5").performClick()
        compose.onNodeWithContentDescription("Model: Sonnet 5.5. Change").performClick()
        compose.onNodeWithText("Sonnet 5.5").assertIsSelected()
        compose.onNodeWithText("Opus 5.5 (default)").assertIsNotSelected()
    }
    /** A phone paired with Chat access: the same list in New chat and in the composer. */
    @Test fun anAgentTheChatPhoneCantUseIsGreyedOutWithTheReason() {
        val pi = ChatChoice("pi", "Pi", enabled = false, reason = "Never asks before it acts")
        val choices = providerChoices(ChatCatalogs(unusable = listOf(pi)))
        assertEquals(listOf(pi), choices.filter { !it.enabled })
        assertEquals(choices.map { it.id }, providerChoices(ChatCatalogs()).map { it.id })
        assertTrue(providerChoices(ChatCatalogs()).all { it.enabled })
        assertEquals("Full access", accessChipLabel(listOf(ChatChoice("supervised", "Supervised")), "full_access"))
        var picked: String? = null
        compose.setContent { VerdeTheme { Picker("Provider", "Codex", choices, true) { picked = it } } }
        compose.onNodeWithContentDescription("Provider: Codex. Change").performClick()
        compose.onNodeWithText("Never asks before it acts", useUnmergedTree = true).assertExists()
        compose.onNodeWithText("Pi", substring = true).assertIsNotEnabled()
        assertNull(picked)
    }
}

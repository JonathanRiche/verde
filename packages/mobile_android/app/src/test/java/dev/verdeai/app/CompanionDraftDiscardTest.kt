package dev.verdeai.app

import androidx.activity.ComponentDialog
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import dev.verdeai.core.*
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.serialization.json.JsonElement
import org.junit.After
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowDialog

/** Cancel and Back ask before a changed Skills or Memory draft is dropped, and close at once otherwise. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class CompanionDraftDiscardTest {
    @get:Rule val compose = createComposeRule()
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
    private val moss = CompanionEntry("m", "Moss")
    private val skillText = "---\nname: triage\n---"

    @After fun tearDown() = scope.cancel()

    @Test fun memoryAsksOnlyWhenTheDraftChanged() {
        val companion = model()
        val edit = MemoryEdit(MemoryFile("memory", "- tea", "m1"))
        var closed = 0
        compose.setContent { VerdeTheme { MemoryEditDialog(companion, moss, null, edit) { closed++ } } }

        cancel()
        assertEquals(1, closed)
        back()
        assertEquals(2, closed)
        prompt().assertDoesNotExist()

        compose.onNodeWithTag("memory-editor").performTextReplacement("- coffee")
        for (leave in listOf(::cancel, ::back)) {
            leave()
            prompt().assertExists()
            compose.onNodeWithText("Keep editing").performClick()
            prompt().assertDoesNotExist()
            assertEquals("- coffee", edit.text.value)
        }
        // Back on the question itself keeps the draft too.
        cancel()
        back()
        prompt().assertDoesNotExist()
        assertEquals(2, closed)

        back()
        compose.onNodeWithText("Discard").performClick()
        assertEquals(3, closed)
    }

    @Test fun skillAsksOnlyWhenTheDraftChanged() {
        val companion = model()
        compose.setContent { VerdeTheme { SkillsTab(companion, moss) } }
        compose.onNodeWithTag("companion-skill-row-triage").performClick()

        for (leave in listOf(::cancel, ::back)) {
            compose.onNodeWithTag("skill-edit-button").performClick()
            compose.onNodeWithTag(SKILL_EDITOR).assertExists()
            leave()
            prompt().assertDoesNotExist()
            compose.onNodeWithTag(SKILL_EDITOR).assertDoesNotExist()
        }

        for (leave in listOf(::cancel, ::back)) {
            compose.onNodeWithTag("skill-edit-button").performClick()
            compose.onNodeWithTag(SKILL_EDITOR).performTextReplacement("$skillText\nmine")
            leave()
            prompt().assertExists()
            compose.onNodeWithText("Keep editing").performClick()
            prompt().assertDoesNotExist()
            compose.onNodeWithTag(SKILL_EDITOR).assertTextContains("$skillText\nmine")
            leave()
            compose.onNodeWithText("Discard").performClick()
            prompt().assertDoesNotExist()
            compose.onNodeWithTag(SKILL_EDITOR).assertDoesNotExist()
            // The skill stays open, and editing starts from the saved text again.
            compose.onNodeWithTag("companion-skill-detail").assertExists()
        }
        compose.onNodeWithTag("skill-edit-button").performClick()
        compose.onNodeWithTag(SKILL_EDITOR).assertTextContains(skillText)
    }

    @Test fun aSkillChipAsksBeforeDroppingAnotherSkillsDraft() {
        val companion = model()
        compose.setContent { VerdeTheme { SkillsTab(companion, moss) } }
        compose.runOnIdle { companion.skillRequest = SkillRequest("m", "triage") }
        compose.onNodeWithTag("companion-skill-detail").assertExists()
        compose.runOnIdle { assertNull(companion.skillRequest) }

        compose.onNodeWithTag("skill-edit-button").performClick()
        compose.onNodeWithTag(SKILL_EDITOR).performTextReplacement("$skillText\nmine")
        // The same skill: its draft just stays open.
        compose.runOnIdle { companion.skillRequest = SkillRequest("m", "triage") }
        prompt().assertDoesNotExist()
        compose.onNodeWithTag(SKILL_EDITOR).assertTextContains("$skillText\nmine")
        compose.runOnIdle { assertNull(companion.skillRequest) }

        compose.runOnIdle { companion.skillRequest = SkillRequest("m", "deploy") }
        prompt().assertExists()
        compose.onNodeWithText("Keep editing").performClick()
        prompt().assertDoesNotExist()
        compose.onNodeWithTag(SKILL_EDITOR).assertTextContains("$skillText\nmine")
        compose.runOnIdle { assertNull(companion.skillRequest) }

        compose.runOnIdle { companion.skillRequest = SkillRequest("m", "deploy") }
        compose.onNodeWithText("Discard").performClick()
        prompt().assertDoesNotExist()
        compose.onNodeWithTag(SKILL_EDITOR).assertDoesNotExist()
        compose.onNodeWithText("deploy").assertExists()
    }

    @Test fun aDraftLeftBehindComesBackWithTheQuestionAndAnotherCompanionsRequestWaits() {
        val companion = model()
        var shown by mutableStateOf(true)
        compose.setContent { VerdeTheme { if (shown) SkillsTab(companion, moss) } }
        compose.onNodeWithTag("companion-skill-row-triage").performClick()
        compose.onNodeWithTag("skill-edit-button").performClick()
        compose.onNodeWithTag(SKILL_EDITOR).performTextReplacement("$skillText\nmine")
        compose.runOnIdle { shown = false }
        compose.runOnIdle { companion.skillRequest = SkillRequest("m", "deploy"); shown = true }
        prompt().assertExists()
        compose.onNodeWithText("Keep editing").performClick()
        compose.onNodeWithTag(SKILL_EDITOR).assertTextContains("$skillText\nmine")

        compose.runOnIdle { companion.skillRequest = SkillRequest("other", "deploy") }
        prompt().assertDoesNotExist()
        compose.runOnIdle { assertEquals(SkillRequest("other", "deploy"), companion.skillRequest) }
    }

    private fun prompt() = compose.onNodeWithText("Discard your changes?")

    private fun cancel() {
        compose.onNodeWithText("Cancel").performClick()
        compose.waitForIdle()
    }

    private fun back() {
        // The top dialog still showing; the latest one created may already be closed.
        compose.runOnUiThread { (ShadowDialog.getShownDialogs().last { it.isShowing } as ComponentDialog).onBackPressedDispatcher.onBackPressed() }
        compose.waitForIdle()
    }

    /** A screen model whose host has Moss with one open skill, without a real core. */
    private fun model(): CompanionModel {
        val signals = object : AppSignals {
            override val foreground = MutableStateFlow(true)
            override val network = MutableStateFlow(NetworkState(true, "n"))
        }
        val store = object : SecureStore {
            override suspend fun get(key: String): String? = null
            override suspend fun put(key: String, value: String) {}
            override suspend fun delete(key: String) {}
        }
        val model = CompanionModel(HostsModel(store, signals) { error("no host expected") }, MutableStateFlow(BrowseState()))
        compose.waitForIdle()
        val skills = CompanionSkillsView(companion_id = "m", loaded = true, supported = true, total = 1,
            skills = listOf(CompanionSkill(name = "triage", fingerprint = "fp1")),
            opened = CompanionOpenedSkill(name = "triage", content = skillText, fingerprint = "fp1"))
        val core = object : CompanionCore {
            override val views = MutableStateFlow<Map<String, JsonElement>>(mapOf(
                "companion_skills" to CoreJson.encodeToJsonElement(CompanionSkillsQuery.serializer(), CompanionSkillsQuery(1, "1", skills, null))))
            override val operations = MutableStateFlow<OperationsQuery?>(null)
            override suspend fun query(selector: String) = views.value[selector] ?: error("missing")
            override suspend fun send(event: (Long, Long) -> Event) {}
        }
        flow<CompanionSession?>(model, "sessionFlow").value = CompanionSession(core, scope)
        flow<CompanionUiState>(model, "mutableState").value =
            CompanionUiState(view = CompanionView(loaded = true, can_edit = true, companions = listOf(moss), crew = CompanionCrew()))
        return model
    }

    @Suppress("UNCHECKED_CAST")
    private fun <T> flow(model: CompanionModel, name: String): MutableStateFlow<T> =
        CompanionModel::class.java.getDeclaredField(name).apply { isAccessible = true }.get(model) as MutableStateFlow<T>
}

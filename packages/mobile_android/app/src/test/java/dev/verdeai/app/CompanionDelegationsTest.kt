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
import org.robolectric.annotation.GraphicsMode

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w412dp-h870dp-night-xhdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class CompanionDelegationsTest {
    @get:Rule val compose = createComposeRule()

    private val item = CompanionDelegation("dlg", "moss", "", "ws", "Shovel Builder", "gameplay-defaults", "gameplay defaults", revision = 4)
    private val audit = CompanionDecisionAuditView("moss", loaded = true, supported = true, has_more = true, items = listOf(
        CompanionDecisionAuditItem("a1", "moss", "decided_by_preference", workspace_id = "ws", title = "Shovel size", summary = "Medium", source_thread_id = "t", created_at_ms = 5),
        CompanionDecisionAuditItem("a2", "moss", "brand_new_event", title = "Other", created_at_ms = 4)))
    private val workspaces = listOf(Workspace("ws", "Shovel Builder", "/ws", true, emptyList(), emptyList()), Workspace("two", "Second", "/two", true, emptyList(), emptyList()))

    @Test fun decisionKindsFollowTheHostsShape() {
        assertTrue(listOf("ui-copy", "abc", "a1-b2").all(::validDecisionType))
        assertFalse(listOf("ab", "UI", "a--b", "-abc", "abc-", "a b c", "a".repeat(49), "").any(::validDecisionType))
    }

    @Test fun togglingEditingDeletingAndPagingSendWhatIsOnScreen() {
        val saved = mutableListOf<CompanionDelegation>()
        val deleted = mutableListOf<String>()
        val pages = mutableListOf<String>()
        val opened = mutableListOf<String>()
        compose.setContent { VerdeTheme {
            DecisionsContent("Moss", CompanionDelegationsView("moss", loaded = true, supported = true, items = listOf(item)), audit, workspaces, canEdit = true,
                onSave = { next, done -> saved += next; done(null) }, onDelete = { it, done -> deleted += it.id; done(null) },
                onMore = { pages += it.id }, onOpenChat = { _, t -> opened += t })
        } }
        compose.onNodeWithTag("delegation-toggle-dlg").assertIsOn().performClick()
        // The scope and the revision that was on screen go along, so another device's change can't be lost.
        assertEquals(item.copy(enabled = false), saved.single())
        compose.onNodeWithTag("delegation-edit-dlg").performClick()
        compose.onNodeWithTag("delegation-type").performTextReplacement("x")
        compose.onNodeWithTag("delegation-save").performScrollTo().assertIsNotEnabled()
        compose.onNodeWithTag("delegation-type").performTextReplacement("Shovel Sizes")
        compose.onNodeWithTag("delegation-ws-two").performScrollTo().performClick()
        compose.onNodeWithTag("delegation-save").performScrollTo().performClick()
        assertEquals(item.copy(decision_type = "shovel-sizes", workspace_id = "two"), saved.last())
        compose.onNodeWithTag("delegation-delete-dlg").performClick()
        assertTrue(deleted.isEmpty())
        compose.onNodeWithTag("delegation-delete-confirm").performClick()
        assertEquals(listOf("dlg"), deleted)
        compose.onNodeWithText("Moss decided, as remembered", substring = true).assertExists()
        compose.onNodeWithText("Brand new event", substring = true).assertExists()
        compose.onNodeWithText("Open chat").performClick()
        assertEquals(listOf("t"), opened)
        compose.onNodeWithTag("decisions-more").performClick()
        assertEquals(listOf("a2"), pages)
    }

    @Test fun aLimitedPhoneIsToldItCanOnlyDelete() {
        val message = "This phone has limited access: it can delete a remembered decision, but not change one."
        assertEquals(message, delegationError("insufficient_scope"))
        compose.setContent { VerdeTheme {
            DecisionsContent("Moss", CompanionDelegationsView("moss", loaded = true, supported = true, items = listOf(item)), audit.copy(items = emptyList()), workspaces, canEdit = true,
                onSave = { _, done -> done(delegationError("insufficient_scope")) }, onDelete = { _, done -> done(null) }, onMore = {}, onOpenChat = { _, _ -> })
        } }
        compose.onNodeWithTag("delegation-toggle-dlg").performClick()
        compose.onNodeWithTag("decisions-error").assertTextEquals(message)
        compose.onNodeWithTag("delegation-delete-dlg").assertIsEnabled()
    }
}

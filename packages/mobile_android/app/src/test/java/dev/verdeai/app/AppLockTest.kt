package dev.verdeai.app

import androidx.compose.material3.Text
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import dev.verdeai.core.SecureStore
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class AppLockTest {
    @get:Rule val compose = createComposeRule()

    @Test fun gateHidesContentUntilUnlocked() {
        val store = object : SecureStore {
            val values = mutableMapOf(AppLockModel.KEY to """{"version":1,"enabled":true,"relock_after":"one_minute","secure_screen":true}""")
            override suspend fun get(key: String): String? = values[key]
            override suspend fun put(key: String, value: String) { values[key] = value }
            override suspend fun delete(key: String) { values.remove(key) }
        }
        val requests = mutableListOf<(AuthOutcome) -> Unit>()
        val auth = object : DeviceAuth {
            override fun available() = true
            override fun authenticate(title: String, done: (AuthOutcome) -> Unit): () -> Unit {
                requests += done
                return {}
            }
        }
        val lock = AppLockModel(store, MutableStateFlow(true), { true }, { 10_000L }, CoroutineScope(Dispatchers.Unconfined))
        compose.setContent { AppLockGate(lock, auth) { Text("secret transcript") } }
        compose.waitForIdle()
        compose.onNodeWithTag(LOCK_SCREEN).assertExists()
        compose.onNodeWithText("secret transcript").assertDoesNotExist()
        // The prompt opens by itself once.
        assertEquals(1, requests.size)
        compose.runOnUiThread { requests.last()(AuthOutcome.Failed(null)) }
        compose.onNodeWithText("Unlock").performClick()
        assertEquals(2, requests.size)
        compose.runOnUiThread { requests.last()(AuthOutcome.Success) }
        compose.waitForIdle()
        compose.onNodeWithTag(LOCK_SCREEN).assertDoesNotExist()
        compose.onNodeWithText("secret transcript").assertIsDisplayed()
    }
}

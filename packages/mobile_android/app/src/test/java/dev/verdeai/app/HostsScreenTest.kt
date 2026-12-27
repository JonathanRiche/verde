package dev.verdeai.app

import android.os.Looper
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.ViewModelStore
import dev.verdeai.core.*
import kotlinx.coroutines.*
import kotlinx.serialization.decodeFromString
import kotlinx.serialization.encodeToString
import org.junit.After
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicInteger

@RunWith(RobolectricTestRunner::class)
@Config(sdk=[35])
class HostsScreenTest {
    @get:Rule val compose = createComposeRule()
    private val models = ViewModelStore()
    private lateinit var model: HostsModel
    private val store = MemoryStore()
    private val cores = CopyOnWriteArrayList<FakeCore>()
    private var offline = false
    private var revoked = false
    private fun await(condition: () -> Boolean) = compose.waitUntil(5000) {
        shadowOf(Looper.getMainLooper()).idle(); condition()
    }
    private fun seed() {
        store.values[HostsModel.CATALOG_KEY]=CoreJson.encodeToString(HostCatalog(
            listOf(SavedHost("alpha","Alpha"),SavedHost("beta","Beta")), "alpha"))
        for (id in listOf("alpha","beta")) for (record in listOf("credential","profile"))
            store.values["vc/1/$id/$record"]="Zml4dHVyZQ=="
    }
    private fun launch(waitReady: Boolean = true, cache: ViewCache? = null) {
        compose.runOnUiThread {
            model=ViewModelProvider(models, object : ViewModelProvider.Factory {
                @Suppress("UNCHECKED_CAST")
                override fun <T : ViewModel> create(modelClass: Class<T>): T = HostsModel(store, cache=cache) { saved ->
                    val fake=FakeCore(saved, offline, revoked).also(cores::add)
                    CoreHost.create(dev.verdeai.core.Config(1,saved.id,saved.label,null,null,1,"",0uL),
                        EffectExecutor(store,saved.id),fake)
                } as T
            })[HostsModel::class.java]
            model.foreground(true)
        }
        compose.setContent { HostsScreen(model, onUse={}) }
        if (waitReady) await { !model.state.value.loading && model.state.value.rows.all { it.view?.lifecycle == Lifecycle.foreground } }
    }
    private fun row(id: String) = model.state.value.rows.single { it.saved.id == id }
    @After fun cleanup() {
        store.deleteGate?.complete(Unit)
        compose.runOnUiThread { models.clear() }
        if (::model.isInitialized) await { cores.all { it.freed } }
    }
    @Test fun signOutIsHostScopedAndRemovalWaitsForDeleteAcknowledgements() {
        seed(); store.deleteGate=CompletableDeferred(); launch()
        compose.onNodeWithContentDescription("Actions for Alpha").performScrollTo().performClick()
        compose.onNodeWithText("Sign out of host").performClick()
        assertFalse(cores.any { core -> core.events.any { it is EventSignOut } })
        compose.onNodeWithText("Sign out",useUnmergedTree=true).performClick()
        await { row("alpha").view?.auth_state == "signing_out" }
        compose.runOnIdle { model.remove("alpha") }
        await { !model.state.value.busy }
        assertEquals(2,model.state.value.rows.size)
        assertTrue(store.values.containsKey("vc/1/alpha/credential"))
        assertFalse(cores.single { it.saved.id == "beta" }.events.any { it is EventSignOut })
        store.deleteGate!!.complete(Unit)
        await { row("alpha").view?.auth_state == "signed_out" }
        assertFalse(store.values.containsKey("vc/1/alpha/credential"))
        assertFalse(store.values.containsKey("vc/1/alpha/profile"))
        assertTrue(store.values.containsKey("vc/1/beta/credential"))
        compose.onNodeWithText("Remove from hosts").performScrollTo().performClick()
        await { model.state.value.rows.size == 1 }
        assertEquals("beta",model.state.value.active)
    }
    @Test fun offlineSignOutOffersExplicitForgetAndWarnsAboutDesktop() {
        seed(); offline=true; launch()
        compose.runOnIdle { model.signOut("alpha") }
        await { row("alpha").operation?.error?.code == "sign_out_unconfirmed" }
        assertTrue(store.deletes.isEmpty())
        compose.onNodeWithText("Remove from this phone anyway").performScrollTo().performClick()
        compose.onNodeWithText("Cancel",useUnmergedTree=true).performClick()
        assertFalse(cores.any { core -> core.events.any { it is EventForgetHost } })
        compose.onNodeWithText("Remove from this phone anyway").performScrollTo().performClick()
        compose.onNodeWithText("Remove anyway",useUnmergedTree=true).performClick()
        await { row("alpha").view?.auth_state == "signed_out" }
        assertEquals(1,cores.single { it.saved.id == "alpha" }.events.count { it is EventForgetHost })
        assertTrue(store.values.containsKey("vc/1/beta/credential"))
    }
    @Test fun forgetThisHostRemovesOnlyThisPhonesPairingAfterConfirming() {
        seed(); offline=true; launch()
        compose.onNodeWithContentDescription("Actions for Alpha").performScrollTo().performClick()
        compose.onNodeWithText(FORGET_HOST_ACTION).performClick()
        compose.onNodeWithText(forgetHostTitle("Alpha")).assertExists()
        compose.onNodeWithText(forgetHostMessage("phone")).assertExists()
        // Cancel leaves everything as it was.
        compose.onNodeWithText("Cancel",useUnmergedTree=true).performClick()
        assertFalse(cores.any { core -> core.events.any { it is EventForgetHost } })
        compose.onNodeWithContentDescription("Actions for Alpha").performScrollTo().performClick()
        compose.onNodeWithText(FORGET_HOST_ACTION).performClick()
        compose.onNodeWithTag(FORGET_HOST_CONFIRM).performClick()
        // Works while the host is unreachable: a local wipe, then the entry leaves the list.
        await { model.state.value.rows.map { it.saved.id } == listOf("beta") && !model.state.value.busy }
        val alpha=cores.single { it.saved.id == "alpha" }.events
        assertEquals(1,alpha.count { it is EventForgetHost })
        assertFalse(alpha.any { it is EventSignOut })
        assertEquals("beta",model.state.value.active)
        assertEquals(listOf("beta"),CoreJson.decodeFromString<HostCatalog>(store.values[HostsModel.CATALOG_KEY]!!).hosts.map { it.id })
        assertFalse(store.values.containsKey("vc/1/alpha/credential"))
        assertTrue(store.values.containsKey("vc/1/beta/credential"))
        assertFalse(cores.single { it.saved.id == "beta" }.events.any { it is EventForgetHost })
    }
    @Test fun aForgottenHostNeverSaysItsConnectionFailedOnItsWayOut() {
        // Its cached chats are cleared twice: as the pairing goes, then as the entry leaves the list.
        val clears=AtomicInteger()
        val lastClear=CompletableDeferred<Unit>()
        val views=object : SecureStore {
            override suspend fun get(key: String): String? = null
            override suspend fun put(key: String,value: String) {}
            override suspend fun delete(key: String) { if (clears.incrementAndGet() == 2) lastClear.await() }
        }
        seed(); launch(cache=ViewCache(views))
        compose.runOnIdle { model.forget("alpha") }
        await { clears.get() == 2 }
        // Still listed while that last clear is being written.
        assertEquals("Signed out",hostStatus(row("alpha")))
        assertFalse(row("alpha").fatal)
        lastClear.complete(Unit)
        await { model.state.value.rows.map { it.saved.id } == listOf("beta") }
    }
    @Test fun forgetIsOfferedForRevokedHostsButNotMidRemoval() {
        val view=HostView("a","A",null,null,null,"failed",Lifecycle.foreground,"repair_required","empty",emptyList(),emptyList(),null,null,false,null)
        assertTrue(canForgetHost(HostRow(SavedHost("a","A"),view)))
        assertTrue(canForgetHost(HostRow(SavedHost("a","A"),view.copy(auth_state="signed_out"))))
        assertFalse(canForgetHost(HostRow(SavedHost("a","A"),view.copy(auth_state="signing_out"))))
        assertFalse(canForgetHost(HostRow(SavedHost("a","A"),view.copy(auth_state="loading"))))
        assertFalse(canForgetHost(HostRow(SavedHost("a","A"),view,fatal=true)))
        assertFalse(canForgetHost(HostRow(SavedHost("a","A"),null)))
        // Word for word the iOS copy (HostsModelTests.testForgetIsOffered…MatchesAndroidWording).
        assertEquals("Forget this host",FORGET_HOST_ACTION)
        assertEquals("Forget Alpha?",forgetHostTitle("Alpha"))
        assertEquals("This removes the pairing from this phone: its credential, host trust and cached chats. " +
            "It doesn't sign out on the host, so this phone may stay listed there until you revoke it on the desktop. " +
            "You can pair again any time.",forgetHostMessage("phone"))
    }
    @Test fun deleteFailureIsVisibleAndRetryUsesCoreWithoutRepeatingRevoke() {
        seed(); store.failDelete=true; launch()
        compose.runOnIdle { model.signOut("alpha") }
        await { row("alpha").operation?.error?.code == "sign_out_delete_failed" }
        assertNotEquals("signed_out",row("alpha").view?.auth_state)
        store.failDelete=false
        compose.onNodeWithText("Retry removal").performScrollTo().performClick()
        await { row("alpha").view?.auth_state == "signed_out" }
        val events=cores.single { it.saved.id == "alpha" }.events
        assertEquals(1,events.count { it is EventSignOut })
        assertEquals(1,events.count { it is EventRetryConnection })
    }
    @Test fun catalogFailureDoesNotEraseHostsAndCanRetry() {
        seed(); store.failRead=true
        launch(waitReady=false)
        await { model.state.value.error != null }
        assertTrue(store.deletes.isEmpty())
        store.failRead=false
        compose.onNodeWithText("Retry loading hosts").performClick()
        await { !model.state.value.loading && model.state.value.rows.size == 2 }
        assertTrue(store.values.containsKey("vc/1/alpha/credential"))
    }
    @Test fun failedSelectionWritePreservesActiveHost() {
        seed(); launch()
        store.failWrite=true
        compose.runOnIdle { model.select("beta") }
        await { model.state.value.error != null && !model.state.value.busy }
        assertEquals("alpha",model.state.value.active)
        assertEquals("alpha",CoreJson.decodeFromString<HostCatalog>(store.values[HostsModel.CATALOG_KEY]!!).active)
        store.failWrite=false
        compose.runOnIdle { model.select("beta") }
        await { model.state.value.active == "beta" }
    }
    @Test fun addPersistsUniqueProfileAndMigratesPrimarySlot() {
        launch()
        assertEquals("primary",model.state.value.active)
        compose.runOnIdle { model.add("Second host") }
        await { model.state.value.rows.size == 2 && !model.state.value.busy }
        val added=model.state.value.rows.last().saved
        assertNotEquals("primary",added.id)
        assertEquals(added.id,model.state.value.pairing)
        assertTrue(store.values[HostsModel.CATALOG_KEY]!!.contains("Second host"))
    }
    private class MemoryStore : SecureStore {
        val values=ConcurrentHashMap<String,String>()
        val deletes=CopyOnWriteArrayList<String>()
        @Volatile var failDelete=false
        @Volatile var failRead=false
        @Volatile var failWrite=false
        @Volatile var deleteGate: CompletableDeferred<Unit>?=null
        override suspend fun get(key: String): String? { if (failRead) throw java.io.IOException("fixture"); return values[key] }
        override suspend fun put(key: String,value: String) { if (failWrite) throw java.io.IOException("fixture"); values[key]=value }
        override suspend fun delete(key: String) {
            deleteGate?.await()
            if (failDelete) throw java.io.IOException("fixture")
            values.remove(key); deletes.add(key)
        }
    }
    private class FakeCore(val saved: SavedHost, val offline: Boolean, revoked: Boolean) : CoreBridge {
        val events=CopyOnWriteArrayList<Event>()
        @Volatile var freed=false
        private var row=HostView(saved.id,saved.label,null,null,null,if (offline) "failed" else "ready",
            Lifecycle.background,if (revoked) "repair_required" else "paired","empty",emptyList(),emptyList(),null,null,false,null)
        private var op: Operation?=null
        private var record="credential"
        private var sequence=0
        private fun delete() = EffectSecureStoreDelete("delete-${sequence++}","1","vc/1/${saved.id}/$record")
        override fun create(config: ByteArray)=1L
        override fun handle(host: Long,event: ByteArray): ByteArray {
            val decoded=CoreJson.decodeFromString<Event>(event.decodeToString())
            events.add(decoded)
            val effects=mutableListOf<Effect>()
            fun wipe(id: String) { op=Operation(id,"pending",null); row=row.copy(auth_state="signing_out",error=null); effects.add(delete()) }
            when(decoded) {
                is EventForeground -> row=row.copy(lifecycle=Lifecycle.foreground)
                is EventBackground -> row=row.copy(lifecycle=Lifecycle.background)
                is EventSignOut -> {
                    check(decoded.host_id == saved.id)
                    if (offline) op=Operation(decoded.intent_id,"uncertain",LocalError(domain="auth",code="sign_out_unconfirmed",message="",retryable=true))
                    else wipe(decoded.intent_id)
                }
                is EventForgetHost -> { check(decoded.host_id == saved.id); wipe(decoded.intent_id) }
                // Without a removal to retry this only reconnects; HostsModel sends it to an offline host by itself.
                is EventRetryConnection -> if (op != null) wipe(decoded.intent_id)
                is EventSecureStoreDone -> {
                    if(decoded.error != null) op=op!!.copy(state="failed",error=LocalError(domain="storage",code="sign_out_delete_failed",message="",retryable=true))
                    else if(record == "credential") { record="profile"; effects.add(delete()) }
                    else { row=row.copy(auth_state="signed_out"); op=op!!.copy(state="succeeded",error=null) }
                }
                else -> Unit
            }
            effects.add(EffectStateChanged("view","1","1",listOf("hosts","operations")))
            return CoreJson.encodeToString(EffectBatch(1,"1",effects)).encodeToByteArray()
        }
        override fun query(host: Long,selector: String)=(if (selector == "operations")
            CoreJson.encodeToString(OperationsQuery(1,"1",OperationsView(listOfNotNull(op)),null))
        else CoreJson.encodeToString(HostsQuery(1,"1",HostsView(listOf(row),listOfNotNull(op)),null))).encodeToByteArray()
        override fun free(host: Long) { freed=true }
    }
}

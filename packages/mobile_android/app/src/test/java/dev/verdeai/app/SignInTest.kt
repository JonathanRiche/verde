package dev.verdeai.app

import android.Manifest
import android.app.Application
import android.content.Intent
import android.os.Looper
import androidx.compose.runtime.*
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.ViewModelStore
import androidx.test.core.app.ApplicationProvider
import dev.verdeai.core.*
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.runBlocking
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

/** Browser sign-in over a scripted core: when the sheet shows, what an answer sends, and what never answers. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w411dp-h1500dp")
class SignInTest {
    @get:Rule val compose = createComposeRule()
    private val models = ViewModelStore()
    private val store = Store()
    private val cores = ConcurrentHashMap<String, SignInCore>()
    private val desk get() = cores.getValue("desk")
    private lateinit var hosts: HostsModel
    private lateinit var model: SignInModel
    private var locked by mutableStateOf(false)
    private var linkAnswer: SignInLink? = null
    private var linkAsked: SignInLinkRequest? = null
    private var announced = 0

    @After fun cleanup() {
        compose.runOnUiThread { models.clear() }
        await { cores.values.all { it.freed } }
        VisibleSignIns.tags = emptySet()
    }

    private fun await(condition: () -> Boolean) = compose.waitUntil(5000) { shadowOf(Looper.getMainLooper()).idle(); condition() }
    private fun exists(matcher: SemanticsMatcher) = compose.onAllNodes(matcher).fetchSemanticsNodes().isNotEmpty()
    private fun shown(text: String) = exists(hasText(text, substring = true))
    private fun tap(matcher: SemanticsMatcher) = compose.onNode(matcher).performSemanticsAction(SemanticsActions.OnClick) { it() }
    private fun arm() { compose.mainClock.advanceTimeBy(SIGN_IN_ARM_MS + 100); compose.waitForIdle() }

    private fun launch(view: SignInView? = ready(), screen: @Composable () -> Unit = {}) {
        store.values[HostsModel.CATALOG_KEY] = CoreJson.encodeToString(HostCatalog(listOf(SavedHost("desk", "My desk"), SavedHost("lab", "Lab")), "lab"))
        compose.runOnUiThread {
            val provider = ViewModelProvider(models, object : ViewModelProvider.Factory {
                @Suppress("UNCHECKED_CAST")
                override fun <T : ViewModel> create(modelClass: Class<T>): T = (if (modelClass == HostsModel::class.java) HostsModel(store) { saved ->
                    val core = SignInCore(saved, if (saved.id == "desk") view else ready(host = "Lab"))
                    cores[saved.id] = core
                    CoreHost.create(Config(1, saved.id, saved.label, null, null, 1, "", 0uL), EffectExecutor(store, saved.id), core)
                } else SignInModel(hosts) { request -> linkAsked = request; linkAnswer }) as T
            })
            hosts = provider[HostsModel::class.java]
            model = provider[SignInModel::class.java]
            hosts.foreground(true)
        }
        compose.setContent {
            val state by hosts.state.collectAsState()
            CompositionLocalProvider(LocalUiClock provides UiClock({ NOW }, ticking = false), LocalAppLocked provides locked) {
                VerdeTheme { screen(); SignInPrompts(model, state) }
            }
        }
        await { model.state.value.hosts.size == 2 }
    }

    /** A change on the computer, announced like the core does. */
    private fun announce(view: SignInView, core: SignInCore = desk) {
        core.view = view
        // Any event publishes the view again; this one is only sent when it differs.
        compose.runOnUiThread { hosts.network(NetworkState(true, "net-${++announced}")) }
        await { model.state.value.view(core.saved.id)?.requests == view.requests && model.state.value.view(core.saved.id)?.state == view.state }
        compose.waitForIdle()
    }

    private fun decisions() = cores.values.flatMap { it.events }.filterIsInstance<EventSigninDecide>()

    @Test fun aWaitingBrowserComesUpByItselfAndAllowSendsWhatWasShown() {
        launch(ready(FIRST))
        await { shown("Sign in to Verde on Desk?") }
        for (text in listOf("Chrome on Android", "Desk", "Sam (sam@example.com)", "100.64.0.7", "Allow it only if the browser shows this code.", "Expires in 2:00"))
            assertTrue(text, shown(text))
        assertTrue(exists(hasContentDescription("Code 7, K, Q, 4")))
        compose.onNode(KEEP).assertIsOn()
        compose.onNode(hasContentDescription("Full", substring = true) and isSelectable()).assertIsSelected()
        // A tap that was meant for the screen below doesn't answer.
        compose.onNodeWithText("Allow").assertIsNotEnabled()
        arm()
        tap(hasContentDescription("Chat, Chat, with", substring = true) and isSelectable())
        assertTrue(decisions().isEmpty())
        tap(hasText("Allow"))
        await { shown("Allowed. Go back to the browser") }
        val sent = decisions().single()
        assertEquals(listOf(FIRST.request_id, "7KQ4", true, true, "chat"), listOf(sent.request_id, sent.match_code, sent.allow, sent.remember, sent.preset))
        assertTrue(cores.getValue("lab").events.none { it is EventSigninDecide })
        tap(hasText("Done"))
        await { model.state.value.prompt == null }
    }

    @Test fun keepingItSignedInCanBeTurnedOffAndIsOfferedOnlyToABrowserThatAsked() {
        launch(ready(FIRST))
        await { exists(KEEP) }
        arm()
        tap(KEEP)
        tap(hasText("Allow"))
        await { decisions().size == 1 }
        assertFalse(decisions().single().remember)
        await { shown("Allowed.") }
        tap(hasText("Done"))
        announce(ready(SECOND))
        await { shown("Firefox on Linux") }
        assertFalse(exists(KEEP))
        assertTrue(shown("It stays signed in for 8 hours."))
        arm()
        tap(hasText("Allow"))
        await { decisions().size == 2 }
        assertEquals(listOf(SECOND.request_id, "2222", false), decisions().last().let { listOf(it.request_id, it.match_code, it.remember) })
    }

    @Test fun denyAndClosingAreDifferentThings() {
        launch(ready(FIRST, SECOND))
        await { shown("Chrome on Android") }
        tap(hasContentDescription("Close"))
        // Closing answers nothing; the next browser gets its turn, the closed one doesn't come back.
        await { shown("Firefox on Linux") && !shown("Chrome on Android") }
        assertTrue(decisions().isEmpty())
        arm()
        tap(hasText("Deny"))
        await { shown("Denied. The browser was not let in.") }
        assertEquals(listOf(SECOND.request_id, false, false), decisions().single().let { listOf(it.request_id, it.allow, it.remember) })
        tap(hasText("Done"))
        compose.waitForIdle()
        announce(ready(FIRST))
        assertNull(model.state.value.prompt)
        // It can still be opened by hand.
        compose.runOnUiThread { model.open(SignInOpen(hostId = "desk", requestId = FIRST.request_id)) }
        await { shown("Chrome on Android") }
    }

    @Test fun aNewerRequestNeverReplacesTheOneOnScreen() {
        launch(ready(FIRST))
        await { shown("Chrome on Android") }
        announce(ready(SECOND, FIRST))
        assertTrue(shown("Chrome on Android") && !shown("Firefox on Linux"))
        // Nor can the same request change its code under the eye.
        announce(ready(FIRST.copy(match_code = "9999"), SECOND))
        assertTrue(exists(hasContentDescription("Code 7, K, Q, 4")))
        announce(ready(SECOND))
        assertTrue(shown("already answered or has expired"))
        assertFalse(exists(hasText("Allow")))
        assertTrue(decisions().isEmpty())
        tap(hasText("Done"))
        await { shown("Firefox on Linux") }
    }

    @Test fun noChoiceOrTapCarriesOverToTheNextRequest() {
        launch(ready(FIRST, THIRD))
        await { shown("Chrome on Android") }
        arm()
        tap(hasContentDescription("Monitor", substring = true) and isSelectable())
        tap(KEEP)
        // It runs out, and the next browser comes up.
        announce(ready(THIRD))
        await { shown("already answered or has expired") }
        tap(hasText("Done"))
        await { shown("Edge on Windows") }
        compose.onNodeWithText("Allow").assertIsNotEnabled()
        compose.onNode(hasContentDescription("Full", substring = true) and isSelectable()).assertIsSelected()
        compose.onNode(KEEP).assertIsOn()
        // A tap that was made for the one before answers nothing.
        compose.runOnUiThread { model.answer(FIRST.request_id, true, true, "full") }
        assertTrue(decisions().isEmpty())
        arm()
        tap(hasText("Allow"))
        await { decisions().size == 1 }
        assertEquals(listOf(THIRD.request_id, "3333", true, "full"), decisions().single().let { listOf(it.request_id, it.match_code, it.remember, it.preset) })
    }

    @Test fun lateAndFailedAnswersArePlainMessages() {
        launch(ready(FIRST))
        await { shown("Chrome on Android") }
        arm()
        desk.failure = LocalError(domain = "signin", code = "offline", message = "Not connected. Nothing was changed.", retryable = true)
        tap(hasText("Allow"))
        await { shown("Not connected. Nothing was changed.") }
        // Still there to be answered, by another tap.
        desk.failure = null
        desk.outcome = "gone"
        compose.onNodeWithText("Allow").assertIsEnabled()
        tap(hasText("Allow"))
        await { shown("already answered or has expired") }
        assertEquals(2, decisions().size)
        assertFalse(shown("Not connected."))
    }

    @Test fun nothingShowsOrCanBeAnsweredWhileLocked() {
        locked = true
        launch(ready(FIRST))
        await { model.state.value.prompt?.requestId == FIRST.request_id }
        compose.waitForIdle()
        assertFalse(exists(hasTestTag(SIGN_IN_SHEET)))
        assertTrue(VisibleSignIns.tags.isEmpty())
        // It ran out behind the lock: nobody saw it, so there is nothing to tell.
        announce(ready())
        assertNull(model.state.value.prompt)
        announce(ready(SECOND))
        compose.runOnUiThread { locked = false }
        await { shown("Firefox on Linux") }
        await { VisibleSignIns.tags == setOf(NotificationTags.signIn("desk", SECOND.request_id)) }
        assertTrue(decisions().isEmpty())
    }

    @Test fun aLinkOnlyOpensItsRequest() {
        launch(ready())
        linkAnswer = SignInLink("ok", "desk", SECOND.request_id)
        desk.refreshed = ready(FIRST, SECOND)
        compose.runOnUiThread { hosts.showSignIn(SignInOpen(link = "verde://signin?fixture")) }
        await { shown("Firefox on Linux") }
        assertEquals("verde://signin?fixture", linkAsked?.link)
        assertEquals(listOf(SignInLinkHost("desk", "rt-desk"), SignInLinkHost("lab", "rt-lab")), linkAsked?.hosts)
        assertNull(hosts.state.value.signIn)
        assertTrue(decisions().isEmpty())
        assertEquals("lab", hosts.state.value.active)
    }

    @Test fun linksThatLeadNowhereSaySo() {
        launch(ready())
        fun open(answer: SignInLink?, text: String) {
            linkAnswer = answer
            compose.runOnUiThread { hosts.showSignIn(SignInOpen(link = "verde://signin?fixture")) }
            await { shown(text) }
            tap(hasText("Done"))
            await { model.state.value.prompt == null }
        }
        open(SignInLink("invalid"), "isn't a working sign-in link")
        open(null, "isn't a working sign-in link")
        open(SignInLink("unknown_host"), "isn't paired with that computer")
        open(SignInLink("ok", "desk", FIRST.request_id), "already answered or has expired")
        assertTrue(decisions().isEmpty())
    }

    @Test fun aPhoneThatMayNotApproveShowsNothingByItself() {
        launch(SignInView(state = "denied"))
        assertNull(model.state.value.prompt)
        compose.runOnUiThread { model.open(SignInOpen(hostId = "desk", requestId = FIRST.request_id)) }
        await { shown("This phone can't let browsers in to this computer.") }
        desk.view = SignInView(state = "unsupported")
        tap(hasText("Done"))
        compose.runOnUiThread { model.open(SignInOpen(hostId = "desk", requestId = FIRST.request_id)) }
        await { shown("Update Verde on this computer") }
    }

    @Test fun devicesOffersItOnlyWhereItWorksAndRemovingAsksFirst() {
        var page by mutableStateOf<String?>(null)
        launch(ready(browsers = listOf(BROWSER))) {
            val state by model.state.collectAsState()
            page?.let { id ->
                BrowserSignInScreen("My desk", state.view(id), state.notices[id], onRequest = { model.open(SignInOpen(hostId = id, requestId = it)) },
                    onRemove = { model.revoke(id, it) }, onLink = {}, onRetry = {}, onBack = {})
            } ?: HostsScreen(hosts, signIns = state, onBrowserSignIn = { page = it })
        }
        assertTrue(exists(hasContentDescription("Browser sign-in on My desk, 1 browser signed in")))
        announce(SignInView(state = "denied"))
        assertFalse(exists(hasContentDescription("Browser sign-in on My desk", substring = true)))
        announce(ready(browsers = listOf(BROWSER)))
        tap(hasContentDescription("Browser sign-in on My desk", substring = true))
        await { shown("No browser is waiting.") }
        for (text in listOf("Safari on iPhone", "Permissions: Chat", "Last used 5 min ago", "Access ends")) assertTrue(text, shown(text))
        tap(hasContentDescription("Remove Safari on iPhone"))
        await { shown("Remove Safari on iPhone?") }
        tap(hasText("Cancel"))
        assertTrue(desk.events.none { it is EventSigninRevoke })
        tap(hasContentDescription("Remove Safari on iPhone"))
        await { shown("Remove Safari on iPhone?") }
        tap(hasText("Remove") and !hasContentDescription("Remove Safari on iPhone"))
        await { desk.events.any { it is EventSigninRevoke } }
        assertEquals(BROWSER.device_id, desk.events.filterIsInstance<EventSigninRevoke>().single().device_id)
    }

    @Test fun aWaitingRowShowsItsCodeAndOpensTheSheet() {
        launch(ready(FIRST)) {
            val state by model.state.collectAsState()
            BrowserSignInScreen("My desk", state.view("desk"), null, onRequest = { model.open(SignInOpen(hostId = "desk", requestId = it)) },
                onRemove = {}, onLink = {}, onRetry = {}, onBack = {})
        }
        await { exists(hasContentDescription("Close")) }
        tap(hasContentDescription("Close"))
        await { model.state.value.prompt == null }
        tap(hasContentDescription("Chrome on Android, Sam (sam@example.com), code 7, K, Q, 4"))
        await { exists(hasTestTag(SIGN_IN_SHEET)) }
        assertTrue(decisions().isEmpty())
    }

    @Test fun aNotificationOnlyOpensTheRequest() {
        val app = ApplicationProvider.getApplicationContext<Application>()
        shadowOf(app).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        val push = PushNotification(api_version = 1, opened = true, update_required = false, error = null, host_id = "desk", workspace_id = null,
            thread_id = null, turn_id = null, kind = "sign_in", attention = null, channel = "attention", title = "Sign in to Verde on Desk?",
            body = "A browser is asking. Open Verde to review it.", deep_link = "verde://signin", actions = listOf("open", "approve", "deny"),
            dedupe_key = "desk:x:sign_in", duplicate = false, sign_in_request_id = FIRST.request_id)
        val notifier = PushNotifier(app)
        for (hidden in listOf(true, false)) {
            val notification = notifier.build(push, hidden)
            assertEquals("no buttons, whatever the payload says", 0, notification.actions?.size ?: 0)
            assertEquals(PushNotifier.SIGN_IN_TIMEOUT_MS, notification.timeoutAfter)
        }
        assertEquals("A browser wants to sign in", pushLabel("sign_in"))
        val intent: Intent = shadowOf(notifier.build(push, false).contentIntent).savedIntent
        val action = requireNotNull(NotificationIntents.parse(intent))
        assertEquals(NotificationVerb.Open to FIRST.request_id, action.verb to action.signInRequestId)
        assertNull(NotificationIntents.parse(Intent(intent).putExtra("verb", "approve"))?.signInRequestId)

        launch(ready())
        desk.refreshed = ready(FIRST)
        val outcome = runBlocking { NotificationActionRunner(hosts, MutableStateFlow(null), unlocked = { error("an open doesn't wait") }).run(action) }
        assertEquals(ActionOutcome.Opened, outcome)
        await { shown("Chrome on Android") }
        assertEquals("lab", hosts.state.value.active)
        assertTrue(decisions().isEmpty())
        // The sheet asked already: a late notification for the same browser stays away.
        await { NotificationTags.of(push) in VisibleSignIns.tags }
        notifier.show(push, false)
        assertEquals(0, shadowOf(app.getSystemService(android.app.NotificationManager::class.java)).size())
        VisibleSignIns.tags = emptySet()
        notifier.show(push, false)
        assertEquals(1, shadowOf(app.getSystemService(android.app.NotificationManager::class.java)).size())
    }

    @Test fun onlyAFreshListPromptsAndAnOldOneNeverEndsASheet() {
        val waiting = SignInQuery(1, "9", ready(FIRST), null)
        assertEquals(FIRST, nextSignIn(listOf("desk"), mapOf("desk" to waiting), emptySet())?.request)
        assertNull(nextSignIn(listOf("desk"), mapOf("desk" to waiting), setOf(signInKey("desk", FIRST.request_id))))
        assertNull(nextSignIn(listOf("desk"), mapOf("desk" to waiting.copy(data = ready(FIRST).copy(state = "loading"))), emptySet()))
        assertNull(nextSignIn(listOf("desk"), mapOf("desk" to waiting.copy(data = ready(FIRST).copy(busy_ids = listOf(FIRST.request_id)))), emptySet()))
        val asked = SignInPrompt(hostId = "desk", requestId = FIRST.request_id)
        assertEquals(asked, signInStep(asked, SignInQuery(1, "9", ready(), null)))
        assertEquals(asked.copy(since = 10), signInStep(asked.copy(since = 10), SignInQuery(1, "9", ready(), null)))
        assertEquals(SignInPhase.Gone, signInStep(asked.copy(since = 10), SignInQuery(1, "10", ready(), null)).phase)
        val open = asked.copy(since = 1, phase = SignInPhase.Ask, request = FIRST)
        // Reconnecting keeps it; an answer on its way decides for itself.
        assertEquals(open, signInStep(open, SignInQuery(1, "10", SignInView(state = "loading"), null)))
        assertEquals(open.copy(sending = true), signInStep(open.copy(sending = true), SignInQuery(1, "10", ready(), null)))
        assertEquals("0:01", signInTimeLeft(1, 0))
        assertEquals("0:00", signInTimeLeft(0, 5))
    }

    private class Store : SecureStore {
        val values = ConcurrentHashMap<String, String>()
        override suspend fun get(key: String): String? = values[key]
        override suspend fun put(key: String, value: String) { values[key] = value }
        override suspend fun delete(key: String) { values.remove(key) }
    }

    private class SignInCore(val saved: SavedHost, @Volatile var view: SignInView?) : CoreBridge {
        val events = CopyOnWriteArrayList<Event>()
        @Volatile var freed = false
        @Volatile var refreshed: SignInView? = null
        @Volatile var failure: LocalError? = null
        @Volatile var outcome: String? = null
        private var revision = 1
        private var operations = emptyList<Operation>()
        private var row = HostView(saved.id, saved.label, null, "rt-${saved.id}", null, "ready", Lifecycle.background, "paired", "ready",
            emptyList(), listOf("device:write"), null, null, false, null)
        override fun create(config: ByteArray) = 1L
        override fun handle(host: Long, event: ByteArray): ByteArray {
            val decoded = CoreJson.decodeFromString<Event>(event.decodeToString())
            events.add(decoded)
            revision++
            when (decoded) {
                is EventForeground -> row = row.copy(lifecycle = Lifecycle.foreground)
                is EventSigninRefresh -> { refreshed?.let { view = it }; settle(decoded.intent_id) }
                is EventSigninDecide -> {
                    if (failure == null) view = view!!.copy(requests = view!!.requests.filter { it.request_id != decoded.request_id },
                        answer = SignInAnswer(decoded.intent_id, decoded.request_id, outcome ?: if (decoded.allow) "allowed" else "denied"))
                    settle(decoded.intent_id, failure)
                }
                is EventSigninRevoke -> settle(decoded.intent_id)
                else -> Unit
            }
            val changed = EffectStateChanged("s$revision", "1", "$revision", listOf("hosts", "operations", "signin"))
            return CoreJson.encodeToString(EffectBatch(1, "$revision", listOf<Effect>(changed))).encodeToByteArray()
        }
        private fun settle(id: String, error: LocalError? = null) { operations = operations + Operation(id, if (error == null) "succeeded" else "failed", error) }
        override fun query(host: Long, selector: String): ByteArray = when (selector) {
            "signin" -> CoreJson.encodeToString(SignInQuery(1, "$revision", view, null))
            "operations" -> CoreJson.encodeToString(OperationsQuery(1, "$revision", OperationsView(operations), null))
            else -> CoreJson.encodeToString(HostsQuery(1, "$revision", HostsView(listOf(row), operations), null))
        }.encodeToByteArray()
        override fun free(host: Long) { freed = true }
    }

    private companion object {
        const val NOW = 1_700_000_100_000L
        val KEEP = hasContentDescription("Keep it signed in for 30 days", substring = true)
        val FIRST = SignInRequest(request_id = "a1".repeat(16), browser = "Chrome on Android", requester_login = "sam@example.com", requester_name = "Sam",
            requester_address = "100.64.0.7", match_code = "7KQ4", remember = true, expires_at_ms = NOW + 120_000)
        val SECOND = SignInRequest(request_id = "b2".repeat(16), browser = "Firefox on Linux", requester_login = "ana@example.com", requester_name = null,
            requester_address = "100.64.0.9", match_code = "2222", remember = false, expires_at_ms = NOW + 150_000)
        val THIRD = SignInRequest(request_id = "d4".repeat(16), browser = "Edge on Windows", requester_login = "sam@example.com", requester_name = "Sam",
            requester_address = "100.64.0.8", match_code = "3333", remember = true, expires_at_ms = NOW + 160_000)
        val BROWSER = SignInBrowser(device_id = "c3".repeat(16), label = "Safari on iPhone", preset = "chat", created_at_ms = NOW - 3_600_000,
            last_used_at_ms = NOW - 5 * 60_000, expires_at_ms = NOW + 7 * 3_600_000, approved_by = "This phone")
        fun ready(vararg requests: SignInRequest, browsers: List<SignInBrowser> = emptyList(), host: String = "Desk") =
            SignInView(state = "ready", available = true, host = host, requests = requests.toList(), browsers = browsers)
    }
}

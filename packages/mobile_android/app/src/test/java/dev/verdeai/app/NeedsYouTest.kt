package dev.verdeai.app

import androidx.compose.runtime.*
import androidx.compose.foundation.layout.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.unit.dp
import dev.verdeai.core.*
import kotlinx.coroutines.*
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

private val STRUCTURED = listOf("chat.questions.v1", DELEGATION_CAPABILITY)

private fun question(id: String, at: Long? = null, title: String = "Pick $id", quiet: Boolean = false, status: String = "open") =
    ChatQuestionCard(id, "ws", "t-$id", "turn", title, status, listOf(ChatQuestion("q", "Which?", "text")), created_at_ms = at, quiet = quiet,
        companion_id = "moss", companion_name = "Moss", companion_thread_id = "moss-chat")

private fun needsCard(kind: String, id: String, at: Long = 0, thread: String = "", host: CompanionLinkHost? = null) =
    CompanionNeedsYouCard(kind, id, "moss", title = "$kind $id", workspace_id = "ws", thread_id = thread, host = host, created_at_ms = at)

private fun chat(id: String, status: String = "idle", subtitle: String = "") =
    ThreadSummary("ws", id, id, "codex", null, null, true, false, null, status, "Today", orchestration_subtitle = subtitle)

private fun device(id: String, runtime: String? = "rt-$id", capabilities: List<String> = STRUCTURED, online: Boolean = true,
    questions: List<ChatQuestionCard> = emptyList(), feed: QuestionFeed = QuestionFeed(loaded = true),
    cards: List<CompanionNeedsYouCard>? = emptyList(), waiting: List<String> = emptyList(), viaAgent: Set<String> = emptySet(), chats: List<ThreadSummary> = emptyList(),
    moss: CompanionEntry = CompanionEntry("moss", "Moss", thread_id = "moss-chat", workspace_id = "home"), inbox: QuestionInbox? = null) = DeviceProjection(id, id,
    HostRow(SavedHost(id, id), HostView(id, id, null, runtime, null, if (online) "ready" else "failed", Lifecycle.foreground, "paired", "ready", capabilities,
        listOf("chat:read", "chat:write"), null, null, false, null, connection = if (online) "ready" else "reconnecting", connection_notice = !online)),
    WorkspacesView(listOf(Workspace("ws", "Shovel Builder", "/ws", true, emptyList(), chats)), false, false, null, HistoryView("", emptyList(), null, false, null)),
    AttentionView(emptyList(), 0, false, needs = waiting.map { AttentionNeed("ws", it, AttentionKind.`needs_approval`, it, "", via_agent = it in viaAgent) }),
    synced = true, companions = CompanionView(loaded = true, supported = true, can_edit = true, companions = listOf(moss), crew = CompanionCrew()),
    questions = questions, inbox = inbox, needs = cards?.let { CompanionNeedsYouView(loaded = true, cards = it) }, questionFeed = feed)

private fun state(vararg devices: DeviceProjection, active: String? = null) = DevicesState(devices.toList(), loaded = true, active = active)

class NeedsYouTest {
    private fun ids(state: DevicesState) = needsYouItems(state).map { it.key }

    @Test fun countIsTheUnionOfQuestionsCardsAndOtherApprovals() {
        val s = state(device("a", questions = listOf(question("q1"), question("q1"), question("gone", status = "snoozed")),
            cards = listOf(needsCard("approval", "ap", thread = "crew"), needsCard("routine_proposal", "r"), needsCard("decision", "q1"),
                needsCard("blocked", "b"), needsCard("budget", "m")),
            waiting = listOf("crew", "plain")))
        // One question, the crew approval (once), the routine and the plain chat's approval.
        assertEquals(4, needsYouCount(s))
        assertEquals(setOf("rt-a/question/q1", "rt-a/approval/ap", "rt-a/routine_proposal/r", "rt-a/chat/ws/plain"), ids(s).toSet())
        // Not the larger of the two sources: another question adds one.
        val more = s.devices.single().let { it.copy(questions = it.questions + question("q2")) }
        assertEquals(5, needsYouCount(state(more)))
    }

    @Test fun approvalsLeadAndTheRestIsOldestFirst() {
        val s = state(device("a", questions = listOf(question("new", 300), question("old", 100), question("ageless")),
            cards = listOf(needsCard("approval", "ap", at = 900), needsCard("self_change", "s", at = 200))))
        assertEquals(listOf("rt-a/approval/ap", "rt-a/question/old", "rt-a/self_change/s", "rt-a/question/new", "rt-a/question/ageless"), ids(s))
    }

    @Test fun oneComputerPairedTwiceCountsOnceThroughTheRouteThatWorks() {
        val dead = device("lan", runtime = "rt", online = false, questions = listOf(question("q1"), question("q0")))
        val live = device("tail", runtime = "rt", questions = listOf(question("q1")))
        val s = state(dead, live, device("other", questions = listOf(question("q1"))), active = "lan")
        assertEquals(listOf("tail", "other"), needsYouItems(s).map { it.device.hostId })
        // The same card id on another computer is another question.
        assertEquals(2, needsYouCount(s))
    }

    @Test fun aCrewApprovalOnAnotherComputerIsCountedOnce() {
        val home = device("home", cards = listOf(needsCard("approval", "ap", thread = "crew", host = CompanionLinkHost("rt-remote", "Remote"))))
        val remote = device("remote", waiting = listOf("crew"))
        assertEquals(1, needsYouCount(state(home, remote)))
        assertEquals(1, needsYouCount(state(remote, home)))
    }

    @Test fun aParentThatOnlyWaitsForItsAgentIsNotASecondApproval() {
        val chats = listOf(chat("parent", "waiting", "1 agent needs approval"), chat("child", "waiting_approval"), chat("unrelated", "waiting_approval"))
        assertEquals(listOf("rt-a/chat/ws/child"), ids(state(device("a", waiting = listOf("parent", "child"), viaAgent = setOf("parent"), chats = chats))))
        // Its own approval counts, and an unrelated waiting chat never hides a parent whose child isn't listed.
        assertEquals(2, needsYouCount(state(device("a", waiting = listOf("parent", "child"), chats = listOf(chats[0].copy(status = "waiting_approval"), chats[1])))))
        assertEquals(2, needsYouCount(state(device("a", waiting = listOf("parent", "unrelated"), chats = chats))))
    }

    @Test fun beforeTheListsLoadTheHostsOwnNumbersStandIn() {
        val moss = CompanionEntry("moss", "Moss", thread_id = "moss-chat", workspace_id = "ws", needs_you = 2, questions_open = 3)
        val loading = device("a", feed = QuestionFeed(), cards = null, moss = moss, waiting = listOf("moss-chat", "plain"))
        // 2 + 3, plus the plain chat; the companion's own chat is already in her number.
        assertEquals(6, needsYouCount(state(loading)))
        assertTrue((needsYouItems(state(loading)).last() as NeedsYouItem.Unlisted).loading)
        assertEquals(3, needsYouCount(state(device("a", questions = listOf(question("q")), cards = listOf(needsCard("routine_proposal", "r")), moss = moss, waiting = listOf("plain")))))
    }

    @Test fun anOlderHostCountsWhatItReportsAndNothingItCannotSend() {
        val moss = CompanionEntry("moss", "Moss", thread_id = "moss-chat", workspace_id = "ws", needs_you = 2)
        val old = device("old", capabilities = emptyList(), feed = QuestionFeed(), cards = null, moss = moss)
        val item = needsYouItems(state(old)).single() as NeedsYouItem.Unlisted
        assertEquals(2, item.count)
        assertFalse(item.loading)
        // With its cards read, its legacy decisions are listed as cards.
        assertEquals(listOf("rt-old/decision/d"), ids(state(old.copy(needs = CompanionNeedsYouView(loaded = true, cards = listOf(needsCard("decision", "d")))))))
        // A panel read for one companion isn't the whole list.
        assertTrue(needsYouItems(state(old.copy(needs = CompanionNeedsYouView(companion_id = "moss", loaded = true)))).single() is NeedsYouItem.Unlisted)
    }

    @Test fun anUnreachableHostsCardsStayButAreStaleAndARevokedOnesGo() {
        val offline = device("a", online = false, questions = listOf(question("q")), cards = listOf(needsCard("routine_proposal", "r")))
        assertTrue(needsYouItems(state(offline)).let { it.size == 2 && it.all { item -> item.stale } })
        assertTrue(needsYouItems(state(device("a", questions = listOf(question("q")), feed = QuestionFeed(true, stale = true)))).single().stale)
        val revoked = offline.copy(row = offline.row!!.copy(view = offline.view!!.copy(auth_state = "repair_required")))
        assertEquals(0, needsYouCount(state(revoked)))
    }

    // ---- Cue ----

    @Test fun firstReadPrimesThenEachQuestionIsAnnouncedOnceAcrossReconnects() {
        var cue = CueState()
        fun step(vararg devices: DeviceProjection): List<String> = freshQuestionCue(cue, state(*devices)).let { (next, fresh) -> cue = next; fresh.map { it.card.id } }
        val unread = device("a", feed = QuestionFeed(), questions = emptyList())
        assertEquals(emptyList<String>(), step(unread))
        assertEquals(emptyList<String>(), step(device("a", questions = listOf(question("old")))))
        assertEquals(listOf("new"), step(device("a", questions = listOf(question("old"), question("new")))))
        assertEquals(emptyList<String>(), step(unread))
        assertEquals(emptyList<String>(), step(device("a", questions = listOf(question("old"), question("new")))))
        // The same computer through another pairing announces nothing again; another computer primes on its own.
        assertEquals(emptyList<String>(), step(device("b", runtime = "rt-a", questions = listOf(question("old"), question("new"))), device("c", questions = listOf(question("old")))))
        assertEquals(emptyList<String>(), step(device("a", questions = listOf(question("hush", quiet = true)))))
        assertEquals(emptyList<String>(), step(device("a", questions = listOf(question("hush")))))
        assertEquals(1, needsYouCount(state(device("a", questions = listOf(question("hush", quiet = true))))))
    }

    @Test fun cueWordsBatchAndStayPrivateWhileLocked() {
        val a = device("a")
        val one = NeedsYouItem.Question(a, question("q", title = "Shovel size"), false)
        assertEquals("Moss asks: Shovel size", cueText(listOf(one), locked = false))
        assertEquals("Gameplay asks: Shovel size", cueText(listOf(one.copy(card = one.card.copy(companion_name = null, source = QuestionSource(title = "Gameplay")))), false))
        assertEquals("3 new questions need you", cueText(List(3) { one.copy(card = question("q$it")) }, false))
        assertNull(cueText(listOf(one), locked = true))
        assertNull(cueText(emptyList(), locked = false))
        assertEquals(emptyList<NeedsYouItem.Question>(), pendingCue(listOf(one), setOf(one.key)) { true })
        assertEquals(emptyList<NeedsYouItem.Question>(), pendingCue(listOf(one), emptySet()) { false })
        assertEquals(listOf(one), pendingCue(listOf(one), setOf(one.key)) { false })
    }

    @Test fun turnedOffNotificationsSilenceTheCue() {
        assertTrue(cueAllowed(null, true))
        // Never asked, or a build without push: nobody turned anything off.
        assertTrue(cueAllowed(PushUiState(loaded = true), false))
        assertTrue(cueAllowed(PushUiState(loaded = true, available = true, enabled = true, asked = true), true))
        assertFalse(cueAllowed(PushUiState(loaded = true, available = true, enabled = false, asked = true), true))
        assertFalse(cueAllowed(PushUiState(loaded = true, available = true, enabled = true, asked = true), false))
    }

    @Test fun pendingBrowserSignInsCountDeduplicateExpireAndRespectHostAvailability() {
        val now = 10_000L
        fun req(id: String, browser: String, expires: Long) = SignInRequest(
            request_id = id, browser = browser, requester_login = "user@example.com",
            requester_address = "100.64.0.1", match_code = "4F2K", expires_at_ms = expires,
        )
        fun query(available: Boolean = true, state: String = "ready", host: String = "Studio",
            requests: List<SignInRequest> = emptyList(), busy: List<String> = emptyList()) =
            SignInQuery(api_version = 1L, revision = "1", data = SignInView(state = state, available = available, host = host, requests = requests, busy_ids = busy), error = null)

        val aLimited = device("limited-a", runtime = "rt-a")
        val a1 = device("lan", runtime = "rt-a")
        val a2 = device("tail", runtime = "rt-a")
        val b = device("b", runtime = "rt-b", questions = listOf(question("q1")))
        val denied = device("denied", runtime = "rt-c")
        val offline = device("off", runtime = "rt-d", online = false)
        val signIns = mapOf(
            "limited-a" to query(available = false, state = "denied"),
            "lan" to query(host = "Lightning", requests = listOf(req("r1", "Chrome on Android", now + 60_000), req("exp", "Old", now), req("busy", "Busy", now + 60_000)), busy = listOf("busy")),
            "tail" to query(host = "Lightning", requests = listOf(req("r1", "Chrome on Android", now + 60_000))),
            "b" to query(host = "Studio", requests = listOf(req("r1", "Safari on iOS", now + 30_000))),
            "denied" to query(available = false, state = "denied", requests = listOf(req("r2", "Blocked", now + 60_000))),
            "off" to query(host = "Offline", requests = listOf(req("r3", "OfflineBrowser", now + 60_000))),
        )
        val s = state(aLimited, a1, a2, b, denied, offline)
        val items = needsYouItems(s, signIns, now)
        assertEquals(3, needsYouCount(items))
        // Limited pairing of rt-a does not hide authorized pairing's sign-in; two authorized pairings dedupe; same id on rt-b is distinct.
        assertEquals(listOf("rt-b/signin/r1", "rt-a/signin/r1", "rt-b/question/q1"), items.map { it.key })
        assertEquals("lan", (items[1] as NeedsYouItem.SignIn).device.hostId)
        // Expiry removes rt-b/signin/r1 at its deadline.
        assertEquals(listOf("rt-a/signin/r1", "rt-b/question/q1"), needsYouItems(s, signIns, now + 30_000L).map { it.key })
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w412dp-h870dp-night-xhdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class NeedsYouScreenTest {
    @get:Rule val compose = createComposeRule()
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val clock = UiClock(now = { 600_000L }, ticking = false)

    private fun inbox(vararg cards: ChatQuestionCard) = QuestionInbox(scope).also { it.seed(cards.toList()) }

    @Test fun inboxShowsPlaceAgeAndHostAndOpeningAnswersNothing() {
        val card = question("q", at = 300_000, title = "Shovel size").copy(source = QuestionSource("ws", "Shovel Builder", "t", "Gameplay"))
        val a = device("Studio", questions = listOf(card), inbox = inbox(card), cards = listOf(needsCard("routine_proposal", "r"), needsCard("approval", "ap", thread = "crew")), waiting = listOf("plain"))
        val s = state(a, device("Laptop"))
        val chosen = mutableListOf<CardChoice>()
        val opened = mutableListOf<String>()
        compose.setContent {
            VerdeTheme { CompositionLocalProvider(LocalUiClock provides clock) {
                NeedsYouScreen(s, needsYouItems(s), NeedsYouActions(onOpenQuestion = { _, c -> opened += c.id }, onOpenChat = { _, _, t -> opened += t },
                    onResolve = { _, choice -> chosen += choice }), onBack = {})
            } }
        }
        compose.onNodeWithText("Approvals").assertExists()
        compose.onNodeWithText("Shovel Builder · Gameplay · 5 min ago · on Studio").assertExists()
        compose.onNodeWithText("Submit").assertIsNotEnabled()
        compose.onNodeWithText("Open chat").performClick()
        compose.onNodeWithText("View details").performClick()
        assertEquals(listOf("plain", "q"), opened)
        compose.onNodeWithTag(NEEDS_YOU_LIST).performScrollToNode(hasText("Deny"))
        compose.onNodeWithText("Deny").performClick()
        assertEquals(listOf<CardChoice>(CardChoice.Routine(false)), chosen)
        assertTrue(a.inbox!!.forms.value.none { it.sending || it.failed })
    }

    @Test fun anOldHostOffersToOpenItAndAnEmptyInboxSaysSo() {
        val old = device("Studio", capabilities = emptyList(), feed = QuestionFeed(), cards = null, moss = CompanionEntry("moss", "Moss", needs_you = 2))
        var s by mutableStateOf(state(old))
        var opened = 0
        compose.setContent { VerdeTheme { NeedsYouScreen(s, needsYouItems(s), NeedsYouActions(onOpenHost = { opened++ }), onBack = {}) } }
        compose.onNodeWithText("2 need you on Studio").assertExists()
        compose.onNodeWithText("Open on host").performClick()
        assertEquals(1, opened)
        compose.runOnUiThread { s = state(device("Studio")) }
        compose.onNodeWithText("Nothing needs you right now.").assertExists()
    }

    @Test fun staleRowsCannotBeAnswered() {
        val card = question("q")
        val s = state(device("Studio", online = false, questions = listOf(card), inbox = inbox(card), cards = listOf(needsCard("routine_proposal", "r"))))
        compose.setContent { VerdeTheme { NeedsYouScreen(s, needsYouItems(s), NeedsYouActions(onResolve = { _, _ -> fail() }), onBack = {}) } }
        compose.onNodeWithText("Your answer").performTextInput("Big")
        compose.onNodeWithText("Submit").assertIsNotEnabled()
        compose.onNodeWithTag(NEEDS_YOU_LIST).performScrollToNode(hasText("Approve"))
        compose.onNodeWithText("Approve").assertIsNotEnabled()
    }

    @Test fun buttonStaysWithoutABadgeAndTheBarCarriesIt() {
        var count by mutableStateOf(0)
        var opened = 0
        compose.setContent { VerdeTheme { CompositionLocalProvider(LocalNeedsYou provides NeedsYouState(count) { opened++ }) {
            Column { VerdeTopBar(title = { androidx.compose.material3.Text("Chat") }, chat = true) }
        } } }
        compose.onNodeWithContentDescription("Needs you, nothing waiting").assertHeightIsAtLeast(48.dp).performClick()
        compose.runOnUiThread { count = 3 }
        compose.onNodeWithContentDescription("Needs you, 3").performClick()
        assertEquals(2, opened)
    }

    @Test fun cueIsHeldWhileLockedAndDismissHidesOnlyTheCue() {
        val item = NeedsYouItem.Question(device("Studio"), question("q", title = "Shovel size"), false)
        var locked by mutableStateOf(true)
        var dismissed = 0
        var answered: String? = null
        compose.setContent { VerdeTheme { CompositionLocalProvider(LocalAppLocked provides locked) {
            Box(Modifier.fillMaxSize()) { QuestionCue(listOf(item), onAnswer = { answered = it.key }, onDismiss = { dismissed++ }) }
        } } }
        compose.onNodeWithTag(QUESTION_CUE).assertDoesNotExist()
        compose.onNodeWithText("Shovel size", substring = true).assertDoesNotExist()
        compose.runOnUiThread { locked = false }
        compose.onNodeWithText("Moss asks: Shovel size").assertExists()
        compose.onAllNodes(isFocused()).assertCountEquals(0)
        compose.onNodeWithText("Answer").performClick()
        assertEquals("rt-Studio/question/q", answered)
        compose.onNodeWithText("Dismiss").performClick()
        assertEquals(1, dismissed)
    }

    @Test fun signInRowOpensHumanPromptHidesCodesAndRespectsAppLock() {
        val now = 600_000L
        val req = SignInRequest("req-1", "Chrome on Android", "user@example.com", null, "100.64.0.1", "4F2K", false, now + 125_000L)
        val a = device("Studio")
        val s = state(a)
        val signIns = mapOf("Studio" to SignInQuery(api_version = 1L, revision = "1", data = SignInView(state = "ready", available = true, host = "Studio", requests = listOf(req)), error = null))
        val opened = mutableListOf<Pair<String, String>>()
        var locked by mutableStateOf(true)
        compose.setContent {
            VerdeTheme { CompositionLocalProvider(LocalUiClock provides clock, LocalAppLocked provides locked) {
                NeedsYouScreen(s, needsYouItems(s, signIns, now), NeedsYouActions(onOpenSignIn = { h, r -> opened += h to r }), onBack = {})
            } }
        }
        // While locked, browser details and Review action stay hidden.
        compose.onNodeWithText("Unlock Verde to review").assertExists()
        compose.onNodeWithText("Chrome on Android", substring = true).assertDoesNotExist()
        compose.onNodeWithText("Review").assertDoesNotExist()
        compose.onNodeWithText("4F2K", substring = true).assertDoesNotExist()

        compose.runOnUiThread { locked = false }
        compose.onNodeWithText("Chrome on Android wants to sign in").assertExists()
        compose.onNodeWithText("4F2K", substring = true).assertDoesNotExist()
        compose.onNodeWithText("Allow").assertDoesNotExist()
        compose.onNodeWithText("Deny").assertDoesNotExist()
        compose.onNodeWithText("Review").performClick()
        assertEquals(listOf("Studio" to "req-1"), opened)
    }
}

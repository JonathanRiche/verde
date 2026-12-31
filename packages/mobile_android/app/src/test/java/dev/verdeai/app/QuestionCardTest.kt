package dev.verdeai.app

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Surface
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.unit.dp
import dev.verdeai.core.*
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

private val sample = CoreJson.decodeFromString<ChatQuestionCard>("""{
    "id":"card","workspace_id":"w","thread_id":"t","turn_id":"u","status":"open","title":"Release plan",
    "questions":[
        {"id":"go","kind":"yes_no","question":"Start the internal test today?",
         "options":[{"id":"yes","label":"Yes","recommended":true,"description":"Invite the release team."},{"id":"no","label":"No"}]},
        {"id":"platform","kind":"multi","question":"Which builds should we include?","allow_other":true,
         "default":["android"],"options":[{"id":"android","label":"Android"},{"id":"ios","label":"iOS"}]}
    ]
}""")

class QuestionLogicTest {
    @Test fun otherIsExclusiveForSingleAndAdditiveForMulti() {
        val single = sample.questions.first().copy(kind = "single", allow_other = true)
        val other = QuestionDraft().choose(single, "yes").edit(single, "  Later  ")
        assertEquals(QuestionResponse("go", emptyList(), other = "Later"), other.answer(single))
        assertEquals(QuestionResponse("go", listOf("no")), other.choose(single, "no").answer(single))
        val multi = sample.questions.last()
        val draft = QuestionDraft(multi.default).choose(multi, "ios").choose(multi, "android").edit(multi, "Desktop")
        assertEquals(QuestionResponse("platform", listOf("ios"), "Desktop"), draft.answer(multi))
    }

    @Test fun companionCardsKeepApprovalsAndRemovePrivateDuplicateOrStaleRequests() {
        val owner = CompanionEntry("juniper", "Juniper", thread_id = "owner")
        val card = sample.copy(companion_id = "juniper", thread_id = "child", companion_thread_id = "owner", context_message_id = "context")
        val cards = listOf(card, card.copy(companion_id = "other"), card.copy(status = "delegated"), card.copy(companion_thread_id = "old"))
        assertEquals(listOf(card), companionQuestions(cards, owner))
        assertFalse(card.belongsTo("w", "child"))
        assertTrue(card.belongsTo("w", "owner"))
        assertEquals("row", questionAnchor(card, listOf(ChatRow("row", "assistant", body = "Context", message_id = "context"))))
        val legacy = CompanionNeedsYouView(loaded = true, cards = listOf("approval", "decision", "blocked").map {
            CompanionNeedsYouCard(it, it, owner.id)
        })
        assertEquals(listOf("approval"), companionNeeds(legacy, owner.id, true).map { it.kind })
        assertEquals(listOf("approval", "decision"), companionNeeds(legacy, owner.id, false).map { it.kind })
        assertFalse(ChildStatus.Blocked.needsYou)
        assertTrue(ChildStatus.WaitingApproval.needsYou)
    }

    @Test fun historyAnchorsToItsTurnEvenWhenLaterChatsExist() {
        val rows = listOf(ChatRow("intro", "user", body = "Prompt", message_id = "turn:u:user"),
            ChatRow("call", "system", body = "", message_id = "turn:u:msg:1", tool = ChatTool("1", "tool", "done", title = "ask_user")),
            ChatRow("later", "user", body = "Next", message_id = "turn:v:user"))
        assertEquals("call", questionAnchor(sample, rows))
        assertEquals("intro", questionAnchor(sample, rows.take(1)))
    }

    @Test fun resolvedHistoryRequiresARenderedSourceAndNeverFollowsANewReply() {
        val history = (1..4).map { sample.copy(id = "old$it", status = "resolved", context_message_id = "source$it") }
        val prompt = TranscriptItem.Message(ChatRow("new", "user", body = "Hello", message_id = "v:user"))
        val reply = TranscriptItem.Message(ChatRow("reply", "assistant", body = "Hi", message_id = "turn:v:msg:1"))
        val latest = listOf(prompt, reply)
        fun keys(items: List<TranscriptItem>, cards: List<ChatQuestionCard>) =
            mergeInlineAt(items, questionInlines(items, cards) { TranscriptItem.Extra(it.id) {} }).map { it.key }
        assertEquals(listOf("r:new", "r:reply"), keys(latest, history))
        assertEquals(listOf("r:new", "r:reply", "card"), keys(latest, history + sample))
        val source = TranscriptItem.Message(ChatRow("original", "assistant", body = "Question", message_id = "source2"))
        assertEquals(listOf("r:original", "old2", "r:new", "r:reply"), keys(listOf(source) + latest, history))
        val ask = ChatRow("ask", "system", body = "", message_id = "turn:u:msg:1",
            tool = ChatTool("1", "tool", "done", title = "ask_user"))
        val group = TranscriptItem.ToolGroup(listOf(ask), subagent = false)
        val resolved = sample.copy(status = "resolved")
        assertEquals(listOf(group.key, "card", "r:new", "r:reply"), keys(listOf(group) + latest, listOf(resolved)))
        assertEquals(listOf("r:new", "r:reply"), keys(latest, listOf(resolved.copy(turn_id = "v", context_message_id = "hidden"))))
        assertEquals(listOf("r:reply"), keys(listOf(reply), listOf(resolved.copy(turn_id = "v"))))

        // Resolved decisions created from a remote/local child notification turn anchor to ChildNotice.
        val childRow = ChatRow("child-1", "user", body = "[Verde remote child update]\nChat \"Test\" on richetech blocked: Sent privately for review.",
            message_id = "turn:remote-child-event:r1:comp:2:user")
        val childNotice = TranscriptItem.ChildNotice(childRow, listOf(ChildNotification("r1", ChildStatus.Blocked, "Sent privately for review.", "Test", "richetech")))
        val childResolved = sample.copy(id = "dec-child", status = "resolved", context_message_id = childRow.message_id)
        assertEquals(listOf("r:child-1", "dec-child", "r:new", "r:reply"), keys(listOf(childNotice) + latest, listOf(childResolved)))

        // When a blocked child-event :user row is hidden from the transcript, the resolved decision
        // anchors to that same turn's record_decision tool group and stays in history across later turns.
        val blockedTurn = "turn:child-event:cli-turn-1:comp-1:2"
        val think = TranscriptItem.Think(ChatRow("think-1", "system", body = "Checking", message_id = "$blockedTurn:msg:1"))
        val recordCall = ChatRow("rec-1", "system", body = "", message_id = "$blockedTurn:msg:2",
            tool = ChatTool("2", "tool", "done", title = "MCP Tool record_decision"))
        val recordGroup = TranscriptItem.ToolGroup(listOf(recordCall), subagent = false)
        val blockedResolved = sample.copy(id = "dec-blocked", status = "resolved", turn_id = "dec-blocked",
            context_message_id = "$blockedTurn:user")
        val afterTurn = listOf(think, recordGroup)
        assertEquals(listOf("r:think-1", recordGroup.key, "dec-blocked"), keys(afterTurn, listOf(blockedResolved)))
        val laterPrompt = TranscriptItem.Message(ChatRow("later-u", "user", body = "Follow-up", message_id = "later:user"))
        val laterReply = TranscriptItem.Message(ChatRow("later-a", "assistant", body = "Done", message_id = "turn:later:msg:1"))
        assertEquals(
            listOf("r:think-1", recordGroup.key, "dec-blocked", "r:new", "r:reply", "r:later-u", "r:later-a"),
            keys(afterTurn + latest + listOf(laterPrompt, laterReply), listOf(blockedResolved)),
        )

        // A resolved card whose original turn has paged off NEVER gets pinned to the tail; only open cards do.
        val offPageResolved = sample.copy(id = "dec-recent", status = "resolved", context_message_id = "off-page-source")
        assertEquals(listOf("r:new", "r:reply"), keys(latest, history + offPageResolved))
        assertEquals(listOf("r:new", "r:reply", "card"), keys(latest, history + offPageResolved + sample))

        // Synthetic crew question review/delegate prompts never render as user bubbles (legacy user or new system),
        // and the escalated answered card anchors inline after the review turn's answer_question tool call.
        val reviewTurn = "turn:child-event:question:review:dec-crew-1"
        val synthLegacy = ChatRow("synth-1", "user", author = "You",
            body = "[Verde] A crew question is ready for your review.", message_id = "$reviewTurn:user")
        val synthSystem = ChatRow("synth-2", "system", author = "System",
            body = "[Verde] The user asked you to decide.", message_id = "turn:child-event:question:delegate:dec-crew-1:user")
        val reviewThink = ChatRow("r-think", "system", author = "Think", body = "Reviewing", message_id = "$reviewTurn:msg:1")
        val reviewAnswer = ChatRow("r-ans", "system", author = "Ran command", body = "", message_id = "$reviewTurn:msg:2",
            tool = ChatTool("3", "tool", "done", title = "MCP Tool answer_question"))
        val view = ChatThreadView(
            thread = ThreadSummary("ws", "owner", "Moss", "codex", null, "", true, false, null, "idle", "Today"),
            rows = listOf(synthLegacy, reviewThink, reviewAnswer, synthSystem, prompt.row, reply.row),
            page = ChatPage(false, null, false),
            turn = null,
            approval = null,
            usage = null,
            stale = false,
            error = null,
        )
        val rendered = transcriptItems(view)
        assertTrue(rendered.none { it is TranscriptItem.Message && it.row.id in setOf("synth-1", "synth-2") })
        assertTrue(rendered.none { it is TranscriptItem.Notice && it.row.id == "synth-2" })
        val escalatedWithCtx = sample.copy(
            id = "dec-crew-1", status = "resolved", turn_id = "child-turn-99",
            companion_thread_id = "owner", context_message_id = "$reviewTurn:user",
        )
        val escalatedLegacy = escalatedWithCtx.copy(context_message_id = null)
        assertEquals(listOf("r:r-think", "r:r-ans", "dec-crew-1", "r:new", "r:reply"), keys(rendered, listOf(escalatedWithCtx)))
        assertEquals(listOf("r:r-think", "r:r-ans", "dec-crew-1", "r:new", "r:reply"), keys(rendered, listOf(escalatedLegacy)))
    }

    @Test fun additiveFieldsParseAndTheirAbsenceChangesNothing() {
        val card = CoreJson.decodeFromString<ChatQuestionCard>("""{"id":"c","workspace_id":"w","thread_id":"t","turn_id":"u","title":"T","status":"open","questions":[],
            "created_at_ms":60000,"updated_at_ms":2,"origin":"companion","decision_type":"shovel-size","escalation_reason":"taste","quiet":true,"actions":["delegate"],
            "companion_name":"Moss","source":{"workspace_id":"w","workspace_label":"Shovel Builder","thread_id":"t","title":"Gameplay","runtime_id":null},
            "remember":{"companion_id":"m","runtime_id":"","workspace_id":"w","workspace_label":"Shovel Builder","decision_type":"shovel-size","label":"shovel size","preview":"p"}}""")
        assertTrue(card.quiet)
        assertEquals(QuestionRemember("", "w", "shovel-size"), card.offer?.wire())
        assertNull(card.copy(remember = card.remember!!.copy(preview = " ")).offer)
        assertNull(card.copy(actions = listOf("snooze")).offer)
        assertEquals("Moss", questionOwner(card))
        assertEquals("Shovel Builder · Gameplay · 5 min ago · on Studio", questionPlace(card, "Studio", 360_000))
        // A plain chat's owner is the chat itself, so it isn't named twice.
        assertEquals("Shovel Builder · 5 min ago", questionPlace(card.copy(companion_name = null), null, 360_000))
        assertNull(sample.offer)
        assertNull(questionPlace(sample, null, 0))
        assertTrue(card.sameAsk(card.copy(updated_at_ms = 99, quiet = false, remember = null)))
        assertFalse(card.sameAsk(card.copy(ask = "Something else")))
    }

    @Test fun decisionResolvedWakeRowsParseCleanlyForLegacyUserAndSystemRoles() {
        val multiBody = """
            [Verde decision resolved: Mid-task replies: three calls before building (dec_3ef3aa7fa6e3fabc)]
            The user answered this pending decision:
            - While a task runs, what does plain Enter do? (enter): Keep steering as today; answer is a modifier [steer]
            - Which providers first? (providers): All providers at once [all]
            - When a message changes scope ("drop the migration")? (scope): Acknowledge and steer the running task, showing what changed [steer]

            Continue the waiting work using this decision.
        """.trimIndent()
        val legacyRow = ChatRow("wake-1", "user", author = "You", body = multiBody, message_id = "turn:decision:dec_3ef3aa7fa6e3fabc:user")
        val systemRow = ChatRow("wake-2", "system", author = "System", body = multiBody, message_id = "turn:decision:dec_3ef3aa7fa6e3fabc:user")
        val view = ChatThreadView(
            thread = ThreadSummary("ws", "owner", "Juniper", "claude", null, "", true, false, null, "idle", "Today"),
            rows = listOf(legacyRow, systemRow),
            page = ChatPage(false, null, false),
            turn = null, approval = null, usage = null, stale = false, error = null,
        )
        val items = transcriptItems(view)
        assertEquals(2, items.size)
        for (item in items) {
            val resolved = (item as TranscriptItem.DecisionResolved).resolved
            assertEquals("Mid-task replies: three calls before building", resolved.title)
            assertEquals(listOf(
                "Keep steering as today; answer is a modifier",
                "All providers at once",
                "Acknowledge and steer the running task, showing what changed",
            ), resolved.answers)
        }
        val singleWithParens = """
            [Verde decision resolved: Re-enable Sigil Host in Mac Privacy settings (one last time) (dec_641e71c6b8cb4114)]
            The user answered this pending decision:
            - Have you switched Sigil Host on under both Screen Recording and Accessibility? (granted): Done, verify now [done]

            Continue the waiting work using this decision.
        """.trimIndent()
        assertEquals(
            ResolvedDecisionPrompt("Re-enable Sigil Host in Mac Privacy settings (one last time)", listOf("Done, verify now")),
            parseDecisionResolvedPrompt("system", singleWithParens),
        )
        val proseBody = """
            [Verde decision resolved: Re-grant Sigil Host permissions on Mac Mini (dec_b19809f7296656b0)]
            The user answered this pending decision:
            ok I did both

            Continue the waiting work using this decision.
        """.trimIndent()
        assertEquals(
            ResolvedDecisionPrompt("Re-grant Sigil Host permissions on Mac Mini", listOf("ok I did both")),
            parseDecisionResolvedPrompt("user", proseBody),
        )
        assertNull(parseDecisionResolvedPrompt("assistant", proseBody))
    }

    @Test fun textValidatesUtf8LimitAndWhitespace() {
        val text = ChatQuestion("why", "Why?", "text")
        assertNull(QuestionDraft(input = "  ").answer(text))
        assertNull(QuestionDraft(input = "é".repeat(801)).answer(text))
        assertEquals("Ready", QuestionDraft(input = " Ready ").answer(text)?.text)
    }

    @Test fun remoteResolutionRetiresDraftAndRefreshKeepsUnsentChanges() {
        val form = QuestionForm(sample, mapOf("go" to QuestionDraft(listOf("yes"))))
        assertEquals(listOf(form), reconcileQuestions(listOf(form), listOf(sample)))
        assertEquals(emptyList<QuestionForm>(), reconcileQuestions(listOf(form), listOf(sample.copy(status = "resolved"))))
    }

    @Test fun notificationIsBoundToTheOpenCardAndOption() {
        val action = NotificationAction(NotificationVerb.Answer, "host", "w", "t", "u", "tag", 1, choice = QuestionChoice("card", "go", "no"))
        val card = sample.copy(questions = sample.questions.take(1))
        assertEquals(QuestionResponse("go", listOf("no")), quickAnswer(action, listOf(card)))
        for (stale in listOf(sample, card.copy(status = "resolved"), card.copy(id = "new"), card.copy(turn_id = "v"),
            card.copy(thread_id = "v"), card.copy(workspace_id = "v"), sample.copy(questions = sample.questions.takeLast(1)))) {
            assertNull(quickAnswer(action, listOf(stale)))
        }
        assertNull(quickAnswer(action.copy(choice = QuestionChoice("card", "go", "other")), listOf(card)))
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w412dp-h870dp-night-xhdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class QuestionCardTest {
    @get:Rule val compose = createComposeRule()

    @Test fun actionsUseTheHostAllowlistAndNeverSubmitDraftText() {
        val card = sample.copy(actions = listOf("delegate", "dismiss", "unknown"), companion_name = "Juniper")
        val actions = mutableListOf<QuestionAction>()
        compose.setContent {
            VerdeTheme {
                QuestionCard(card, emptyMap(), false, false, { _, _ -> }, onAction = { actions.add(it) }) { fail() }
            }
        }
        compose.onNodeWithText("Snooze").assertDoesNotExist()
        compose.onNodeWithText("unknown").assertDoesNotExist()
        compose.onNodeWithText("Submit").assertIsNotEnabled()
        compose.onNodeWithText("Let Juniper decide").performClick()
        compose.onNodeWithText("Dismiss").performClick()
        assertEquals(listOf(QuestionAction.Delegate, QuestionAction.Dismiss), actions)
    }

    private val delegable = sample.copy(actions = listOf("delegate"), companion_id = "moss", companion_name = "Moss",
        remember = QuestionOffer("moss", "", "ws", "Shovel Builder", "gameplay-defaults", "gameplay defaults", "Moss · Shovel Builder · gameplay defaults"))

    @Test fun rememberStartsUncheckedAndDelegatingIsOnceByDefault() {
        val once = mutableListOf<QuestionAction>()
        val remembered = mutableListOf<QuestionRemember>()
        var card by mutableStateOf(delegable)
        var error by mutableStateOf<String?>(null)
        compose.setContent {
            VerdeTheme { QuestionCard(card, emptyMap(), false, error != null, { _, _ -> }, onAction = { once.add(it) },
                onRemember = { remembered.add(it) }, error = error) { fail() } }
        }
        compose.onNodeWithText("Let Moss decide").performClick()
        assertTrue(once.isEmpty())
        val box = hasText("Remember for similar decisions") and isToggleable()
        compose.onNode(box).assertIsOff()
        compose.onNodeWithText("Moss · Shovel Builder · gameplay defaults", substring = true, useUnmergedTree = true).assertExists()
        compose.onNodeWithText("Let Moss decide").performClick()
        assertEquals(listOf(QuestionAction.Delegate), once)
        assertTrue(remembered.isEmpty())

        compose.onNodeWithText("Let Moss decide").performClick()
        compose.onNode(box).assertIsOff().performClick().assertIsOn()
        // The offer moved on meanwhile: the confirmation closes, and the box is empty the next time.
        compose.runOnUiThread { error = "scope_changed"; card = delegable.copy(remember = delegable.remember!!.copy(decision_type = "gameplay-tuning", preview = "Moss · Shovel Builder · gameplay tuning")) }
        compose.waitForIdle()
        compose.onNodeWithTag(DELEGATE_CONFIRM).assertDoesNotExist()
        compose.onNodeWithText("What would be remembered has changed", substring = true).assertExists()
        compose.onNodeWithText("Let Moss decide").performClick()
        compose.onNode(box).assertIsOff().performClick()
        compose.onNodeWithText("Let Moss decide").performClick()
        assertEquals(listOf(QuestionRemember("", "ws", "gameplay-tuning")), remembered)
        assertEquals(1, once.size)
    }

    @Test fun anOlderHostOrNoOfferDelegatesOnceWithoutAsking() {
        val once = mutableListOf<QuestionAction>()
        var offered by mutableStateOf(true)
        compose.setContent {
            VerdeTheme {
                // First a host that can't remember, then one that can but offers nothing usable for this card.
                if (offered) QuestionCard(delegable, emptyMap(), false, false, { _, _ -> }, onAction = { once.add(it) }) { fail() }
                else QuestionCard(delegable.copy(remember = QuestionOffer(preview = "x")), emptyMap(), false, false, { _, _ -> },
                    onAction = { once.add(it) }, onRemember = { fail() }) { fail() }
            }
        }
        compose.onNodeWithText("Let Moss decide").performClick()
        compose.runOnUiThread { offered = false }
        compose.onNodeWithText("Let Moss decide").performClick()
        assertEquals(listOf(QuestionAction.Delegate, QuestionAction.Delegate), once)
    }

    @Test fun staleCardsKeepTheFormButCannotBeSent() {
        compose.setContent {
            VerdeTheme { QuestionCard(delegable, mapOf("go" to QuestionDraft(listOf("yes"))), false, false, { _, _ -> }, stale = true) { fail() } }
        }
        compose.onNodeWithText("Submit").assertIsNotEnabled()
        compose.onNodeWithText("Let Moss decide").assertIsNotEnabled()
        compose.onNodeWithText("Yes").assertIsEnabled()
        compose.onNodeWithText("This may be out of date", substring = true).assertExists()
    }

    @Test fun aCompanionsDecisionIsNotShownAsTheUsersAnswer() {
        compose.setContent {
            VerdeTheme { QuestionCard(sample.copy(status = "resolved", companion_name = "Moss", decided_by = "companion",
                answers = listOf(QuestionResponse("go", listOf("yes")))), emptyMap(), false, false, { _, _ -> }) { fail() } }
        }
        compose.onNodeWithText("✓ Release plan · Moss decided: Yes").assertExists()
        compose.onNodeWithText("Answered", substring = true).assertDoesNotExist()
    }

    @Test fun readOnlyDeviceCannotSubmit() {
        compose.setContent {
            VerdeTheme { QuestionCard(sample, emptyMap(), false, false, { _, _ -> fail() }, writable = false) { fail() } }
        }
        compose.onNodeWithText("Yes").assertIsNotEnabled()
        compose.onNodeWithText("Submit").assertDoesNotExist()
        compose.onNodeWithText("This device has read-only access.").assertExists()
    }

    @Test fun groupedFormRequiresExplicitChoiceAndCollapsesAfterSubmit() {
        var result: List<QuestionResponse>? = null
        compose.setContent {
            VerdeTheme {
                Surface(Modifier.fillMaxSize()) {
                    Column(Modifier.verticalScroll(rememberScrollState()).padding(16.dp)) {
                        val drafts = remember { mutableStateMapOf<String, QuestionDraft>() }
                        var card by remember { mutableStateOf(sample) }
                        QuestionCard(card, drafts, false, false, { id, value -> drafts[id] = value }) { answers ->
                            result = answers
                            card = sample.copy(status = "resolved", answers = answers)
                        }
                    }
                }
            }
        }
        compose.onNodeWithText("Recommended").assertExists()
        compose.onNodeWithText("Submit").assertIsNotEnabled()
        compose.onNodeWithText("Android").assertIsOn()
        compose.onNodeWithText("Yes").performClick()
        compose.onNodeWithText("iOS").performClick()
        compose.onNodeWithText("Other…").performTextInput("Desktop")
        compose.onNodeWithText("Submit").performScrollTo().performClick()
        compose.onNodeWithText("✓ Release plan · Answered: Yes · Android, iOS, Desktop").assertExists()
        compose.onNodeWithText("Submit").assertDoesNotExist()
        assertEquals(listOf(QuestionResponse("go", listOf("yes")), QuestionResponse("platform", listOf("android", "ios"), "Desktop")), result)
    }

    @Test fun resolvedDecisionSummaryShowsMultiQuestionChoicesOnOwnLines() {
        compose.setContent {
            VerdeTheme {
                ResolvedDecisionSummary(
                    "Mid-task replies: three calls before building",
                    listOf("Keep steering as today; answer is a modifier", "All providers at once"),
                )
            }
        }
        compose.onNodeWithText("✓ Mid-task replies: three calls before building · Answered:").assertExists()
        compose.onNodeWithText("· Keep steering as today; answer is a modifier").assertExists()
        compose.onNodeWithText("· All providers at once").assertExists()
    }
}

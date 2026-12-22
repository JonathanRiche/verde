package dev.verdeai.app

import dev.verdeai.core.*
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.JsonElement
import org.junit.Assert.*
import org.junit.Test

/** Unit tests for the companion Skills tab helpers, chips, and core session wiring. */
class CompanionSkillsTest {

    @Test fun problemLabelsMatchPlainNotes() {
        assertNull(skillProblemLabel(null))
        assertNull(skillProblemLabel(""))
        assertEquals("Its header needs fixing", skillProblemLabel("invalid_frontmatter"))
        assertEquals("Its name doesn't match its folder", skillProblemLabel("name_mismatch"))
        assertEquals("Too large to open", skillProblemLabel("too_large"))
        assertEquals("Can't be read", skillProblemLabel("invalid_utf8"))
        assertEquals("Can't be read", skillProblemLabel("unreadable"))
        assertEquals("Can't be read", skillProblemLabel("unknown_future_problem"))
    }

    @Test fun emptyStateAndRemoveConfirmUseCompanionAndSkillNames() {
        assertEquals(
            "Moss has no skills yet. Ask Moss to turn something it does well into a skill.",
            skillEmptyText("Moss"),
        )
        assertEquals("This can't be undone.", skillRemoveConfirmText(0L))
        assertEquals(
            "1 other file in its folder will be deleted too. This can't be undone.",
            skillRemoveConfirmText(1L),
        )
        assertEquals(
            "3 other files in its folder will be deleted too. This can't be undone.",
            skillRemoveConfirmText(3L),
        )
    }

    @Test fun sizeLimitCountsUtf8BytesNotCharacters() {
        // 20,000 4-byte emoji = 80,000 UTF-8 bytes (> 64 KB) while String.length is 40,000.
        val emojiOver = "\uD83D\uDE00".repeat(20_000)
        assertTrue(emojiOver.length < SKILL_MAX_BYTES)
        assertTrue(skillUtf8Bytes(emojiOver) > SKILL_MAX_BYTES)
        assertTrue(isSkillTooLarge(emojiOver))

        val exact = "a".repeat(SKILL_MAX_BYTES)
        assertEquals(SKILL_MAX_BYTES, skillUtf8Bytes(exact))
        assertFalse(isSkillTooLarge(exact))
        assertTrue(isSkillTooLarge(exact + "a"))
    }

    @Test fun conflictAndLegacyCopyDetection() {
        assertTrue(isSkillConflict(CompanionSave.Failed("changed", "skill_conflict")))
        assertFalse(isSkillConflict(CompanionSave.Failed("too large", "skill_too_large")))
        assertFalse(isSkillConflict(CompanionSave.Saved()))

        val remaining = listOf(CompanionSkill(name = "triage", legacy = true))
        assertTrue(legacyCopyRemains(remaining, "triage"))
        assertFalse(legacyCopyRemains(remaining, "other"))
        assertFalse(legacyCopyRemains(emptyList(), "triage"))
    }

    @Test fun skillToolCallsProduceSelfChipsLinkedToSkills() {
        fun toolRow(id: String, title: String, status: String = "completed", input: String? = null, output: String? = null) = ChatRow(
            id = id,
            role = "system",
            kind = "tool",
            body = "",
            created_at_ms = 100L,
            tool = ChatTool(id = "call-$id", kind = title, title = title, status = status, input = input, output = output),
        )

        val created = selfChipFrom(toolRow("1", "verde.create_skill", input = """{"name":"triage"}"""))
        assertEquals(SelfChip("1", "\uD83E\uDDE9 Created skill: triage", memory = false, atMs = 100L, skills = true), created)

        val updated = selfChipFrom(toolRow("2", "mcp__verde__update_skill"))
        assertEquals(SelfChip("2", "\uD83E\uDDE9 Updated a skill", memory = false, atMs = 100L, skills = true), updated)

        val removed = selfChipFrom(toolRow("3", "remove_skill"))
        assertEquals(SelfChip("3", "\uD83E\uDDE9 Removed a skill", memory = false, atMs = 100L, skills = true), removed)

        // Codex rows carry the input as plain text; the result names the skill.
        assertEquals("\uD83E\uDDE9 Updated skill: triage", selfChipFrom(toolRow("2b", "verde.update_skill", input = "verde.update_skill\nname: \"triage\"",
            output = "{\n  \"ok\": true,\n  \"result\": {\"companion_id\": \"cmp_1\", \"name\": \"triage\"}\n}"))?.text)

        assertNull(selfChipFrom(toolRow("4", "create_skill", status = "failed")))
        assertNull(selfChipFrom(toolRow("5", "create_skill", status = "in_progress")))
        assertNull(selfChipFrom(toolRow("6", "my_create_skill")))
        // A refused call finishes without failing, but it changed nothing.
        assertNull(selfChipFrom(toolRow("7", "create_skill", output = """{"ok":false,"error":{"code":"skill_exists"}}""")))
        assertNull(selfChipFrom(toolRow("8", "update_soul", output = """{"content":[{"type":"text","text":"{\"ok\":false}"}]}""")))
        assertEquals("9", selfChipFrom(toolRow("9", "update_skill", input = """{"content":"{\"ok\":false}"}""", output = """{"ok":true}"""))?.rowId)
    }

    @Test fun failuresReadLikeIos() {
        assertEquals("This skill changed since you opened it.", skillErrorText("skill_conflict"))
        assertEquals("Too long: skills are capped at 64 KB.", skillErrorText("skill_too_large"))
        assertEquals("Couldn't reach the computer. Try again.", skillErrorText("internal"))
    }

    @Test fun skillsTabSitsDirectlyAfterMemory() {
        val entries = CompanionTab.entries
        assertEquals(entries.indexOf(CompanionTab.Memory) + 1, entries.indexOf(CompanionTab.Skills))
        assertEquals("Skills", CompanionTab.Skills.label)
    }

    @Test fun autoOpenRecoversMissingOpenedSkillWithoutLoopingOrClobberingDraft() {
        assertTrue(shouldAutoOpenSkill(loaded = true, selectedName = "triage", opened = null, editing = false, lastRequestedName = null))
        assertTrue(
            shouldAutoOpenSkill(
                loaded = true,
                selectedName = "triage",
                opened = CompanionOpenedSkill(name = "other"),
                editing = false,
                lastRequestedName = null,
            ),
        )
        // Never loops after requesting once or when already opened (even with an error).
        assertFalse(shouldAutoOpenSkill(loaded = true, selectedName = "triage", opened = null, editing = false, lastRequestedName = "triage"))
        assertFalse(
            shouldAutoOpenSkill(
                loaded = true,
                selectedName = "triage",
                opened = CompanionOpenedSkill(name = "triage", error = LocalError(code = "skill_not_found", message = "missing")),
                editing = false,
                lastRequestedName = null,
            ),
        )
        // Never touches an active draft or an unloaded view.
        assertFalse(shouldAutoOpenSkill(loaded = true, selectedName = "triage", opened = null, editing = true, lastRequestedName = null))
        assertFalse(shouldAutoOpenSkill(loaded = false, selectedName = "triage", opened = null, editing = false, lastRequestedName = null))
    }

    @Test fun callbackGuardRejectsStaleSkillOrCompanionReplies() {
        assertTrue(isCurrentSkillCallback("moss", "triage", "moss", "triage", 1, 1))
        assertFalse(isCurrentSkillCallback("moss", "triage", "moss", "other", 1, 1))
        assertFalse(isCurrentSkillCallback("moss", "triage", "moss", null, 1, 1))
        assertFalse(isCurrentSkillCallback("moss", "triage", "juniper", "triage", 1, 1))
        assertFalse(isCurrentSkillCallback("moss", "triage", "moss", "triage", 1, 2))
    }

    @Test fun sessionDecodesSkillsSelectorAndPreservesConflictCode() = runBlocking {
        val core = object : CompanionCore {
            override val views = MutableStateFlow<Map<String, JsonElement>>(emptyMap())
            override val operations = MutableStateFlow<OperationsQuery?>(null)
            val sent = mutableListOf<Event>()
            override suspend fun query(selector: String) = views.value[selector] ?: error("missing")
            override suspend fun send(event: (Long, Long) -> Event) {
                val e = event(1, 2)
                sent += e
                when (e) {
                    is EventCompanionSkillWrite -> operations.value = OperationsQuery(
                        1,
                        "1",
                        OperationsView(listOf(Operation(e.intent_id, "failed", LocalError(code = "skill_conflict", message = "This skill changed since you opened it.")))),
                        null,
                    )
                    is EventCompanionSkillRemove -> operations.value = OperationsQuery(
                        1,
                        "2",
                        OperationsView(listOf(Operation(e.intent_id, "succeeded", null))),
                        null,
                    )
                    else -> {}
                }
            }
        }
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
        try {
            core.views.value = mapOf(
                COMPANION_SELECTOR to CoreJson.encodeToJsonElement(
                    CompanionQuery.serializer(),
                    CompanionQuery(
                        1,
                        "1",
                        CompanionView(loaded = true, can_edit = true, companions = listOf(CompanionEntry("m", "Moss")), crew = CompanionCrew()),
                        null,
                    ),
                ),
                "companion_skills" to CoreJson.encodeToJsonElement(
                    CompanionSkillsQuery.serializer(),
                    CompanionSkillsQuery(
                        1,
                        "1",
                        CompanionSkillsView(
                            companion_id = "m",
                            loaded = true,
                            supported = true,
                            skills = listOf(CompanionSkill(name = "triage", description = "Triage bugs", fingerprint = "fp1")),
                            total = 1,
                        ),
                        null,
                    ),
                ),
            )
            val session = CompanionSession(core, scope)
            assertEquals("triage", session.skills.value?.skills?.single()?.name)

            session.refreshSkills("m")
            assertEquals("m", core.sent.filterIsInstance<EventCompanionSkillsRefresh>().single().id)

            session.openSkill("m", "triage")
            val open = core.sent.filterIsInstance<EventCompanionSkillOpen>().single()
            assertEquals("m", open.id)
            assertEquals("triage", open.name)

            val writeResult = session.writeSkill("m", "triage", "---\nname: triage\n---", "fp1")
            assertTrue(isSkillConflict(writeResult))
            val write = core.sent.filterIsInstance<EventCompanionSkillWrite>().single()
            assertEquals("fp1", write.expected_fingerprint)

            val removeResult = session.removeSkill("m", "triage")
            assertEquals(CompanionSave.Saved(), removeResult)
            val remove = core.sent.filterIsInstance<EventCompanionSkillRemove>().single()
            assertEquals("triage", remove.name)
        } finally {
            scope.cancel()
        }
    }
}

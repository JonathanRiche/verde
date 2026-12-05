package dev.verdeai.app

import dev.verdeai.core.*
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.serialization.json.JsonElement
import org.junit.Assert.*
import org.junit.Test

/** R9: standing rules, commitments and their inline notices. */
class CompanionR9Test {
    private fun thread(ws: String, id: String, title: String) = ThreadSummary(ws, id, title, "claude", null, null, open = true, archived = false,
        last_activity_at_ms = null, status = "idle", history_bucket = "today")
    private val workspaces = listOf(
        Workspace("w1", "Richetech", "/w1", true, emptyList(), listOf(thread("w1", "t1", "Release checklist"))),
        Workspace(COMPANIONS_WORKSPACE_ID, "Companions", "/c", true, emptyList(), emptyList()))
    private val labels = RuleLabels.of(workspaces)

    private fun rule(id: String, scope: CompanionRuleScope, ws: String = "", t: String = "", text: String = "manual checks only",
        manual: Boolean = false, watch: Boolean = false, link: Boolean = false, source: CompanionRuleSource = CompanionRuleSource("", "", ""),
        by: String = "user", at: Long = 0, label: String = "") =
        CompanionRule(id, "a", scope, ws, t, text, manual, watch, link, source, by, at, at, label)

    @Test fun scopeLabelsResolveFromIdsWithTheDaemonsLabelAsFallback() {
        assertEquals("Everywhere", ruleScopeLabel(rule("r1", CompanionRuleScope.`global`), labels))
        assertEquals("Richetech", ruleScopeLabel(rule("r2", CompanionRuleScope.`workspace`, "w1"), labels))
        assertEquals("Release checklist", ruleScopeLabel(rule("r3", CompanionRuleScope.`thread`, "w1", "t1"), labels))
        assertEquals("Old project", ruleScopeLabel(rule("r4", CompanionRuleScope.`workspace`, "gone", label = "Old project"), labels))
        assertEquals("A chat", ruleScopeLabel(rule("r5", CompanionRuleScope.`thread`, "w1", "unknown"), labels))
    }

    @Test fun flagsSourceAndDrafts() {
        val r = rule("r1", CompanionRuleScope.`workspace`, "w1", manual = true, watch = true, link = true, at = 1_000,
            source = CompanionRuleSource("verde-companions", "ta", "m9"), by = "companion")
        assertEquals(listOf("Manual only", "No watch", "No Crew link"), ruleFlags(r))
        assertEquals("from your message · 5 min ago", ruleSourceLabel(r, "Juniper", 1_000 + 5 * 60_000))
        assertEquals("verde-companions" to "ta", ruleSourceChat(r))
        assertEquals("saved by Juniper", ruleSourceLabel(rule("r2", CompanionRuleScope.`global`, by = "companion"), "Juniper", 0))
        assertEquals("added by you", ruleSourceLabel(rule("r2", CompanionRuleScope.`global`), "Juniper", 0))
        assertNull(ruleSourceChat(rule("r2", CompanionRuleScope.`global`)))
        // Drafts need text, and the ids their scope names.
        assertFalse(RuleDraft(text = "  ").complete)
        assertTrue(RuleDraft(text = "be brief").complete)
        assertFalse(RuleDraft(scope = CompanionRuleScope.`workspace`, text = "x").complete)
        assertFalse(RuleDraft(scope = CompanionRuleScope.`thread`, workspaceId = "w1", text = "x").complete)
        assertTrue(RuleDraft(scope = CompanionRuleScope.`thread`, workspaceId = "w1", threadId = "t1", text = "x").complete)
        assertEquals(RuleDraft("r1", CompanionRuleScope.`workspace`, "w1", "", "manual checks only", true, true, true), RuleDraft.of(r))
        assertEquals("a b", cleanRuleText(" a\nb "))
        assertEquals(500, cleanRuleText("é".repeat(400)).toByteArray().size)
    }

    @Test fun commitmentsSplitIntoOpenAndResolvedNewestFirst() {
        val list = listOf(CompanionCommitment("c1", text = "send the Android update"),
            CompanionCommitment("c2", text = "old", status = CompanionCommitmentStatus.`done`, resolved_at_ms = 5),
            CompanionCommitment("c3", text = "older", status = CompanionCommitmentStatus.`dropped`, resolved_at_ms = 9))
        assertEquals(listOf("c1"), openCommitments(list).map { it.id })
        assertEquals(listOf("c3", "c2"), resolvedCommitments(list).map { it.id })
        assertEquals("Dropped", commitmentStatusLabel(CompanionCommitmentStatus.`dropped`))
    }

    @Test fun anOlderHostHidesTheRulesTab() {
        assertFalse(rulesHidden(null, null))
        assertFalse(rulesHidden(CompanionRulesView(supported = false), CompanionCommitmentsView()))
        assertTrue(rulesHidden(CompanionRulesView(supported = false), CompanionCommitmentsView(supported = false)))
        assertEquals("Update verde on your computer to use companion rules.", ruleError("method_not_found"))
        assertEquals("A companion can keep up to 50 rules.", ruleError("too_many_rules"))
    }

    private fun tool(id: String, title: String, input: String, output: String? = null, status: String = "completed") =
        ChatRow(id, "assistant", kind = "tool", body = "", created_at_ms = 50, tool = ChatTool(id, "mcp", status, title = title, input = input, output = output))

    @Test fun ruleToolsBecomeAnchoredChips() {
        val saved = ruleChipFrom(tool("t1", "verde.add_rule", """{"text":"manual checks only","scope":"workspace","workspace_id":"w1"}"""), labels)!!
        assertEquals("📌 Rule saved · Richetech — manual checks only", saved.text)
        assertEquals("t1", saved.rowId)
        // The daemon's reply (inside MCP text content) wins over the input.
        val updated = ruleChipFrom(tool("t2", "verde.update_rule", """{"id":"rule_1","manual_only":true}""",
            """[{"type":"text","text":"{\"rule\":{\"id\":\"rule_1\",\"scope\":\"global\",\"text\":\"ask first\"},\"created\":false}"}]"""), labels)!!
        assertEquals("📌 Rule updated · Everywhere — ask first", updated.text)
        assertEquals("📌 Rule removed", ruleChipFrom(tool("t3", "verde.remove_rule", """{"id":"rule_1"}"""), labels)!!.text)
        assertNull(ruleChipFrom(tool("t4", "verde.add_rule", "{}", status = "failed"), labels))
        assertNull(ruleChipFrom(tool("t5", "git_commit", """{"message":"x"}"""), labels))
        assertNull(ruleChipFrom(tool("t6", "commit", """{"message":"fix"}"""), labels))
        assertEquals("🗒 Will follow up: send the Android update",
            ruleChipFrom(tool("t7", "verde.commit", """{"text":"send the Android update"}"""), labels)!!.text)
        assertEquals("🗒 Dropped a follow-up", ruleChipFrom(tool("t8", "verde.resolve_commitment", """{"id":"cmt_1","status":"dropped"}"""), labels)!!.text)
        // Anchored at the tool row, or its collapsed group, through later turns (R8).
        val group = TranscriptItem.ToolGroup(listOf(tool("t1", "verde.add_rule", """{"text":"x","scope":"global"}"""), tool("t9", "verde.read", "{}")), false)
        val items = listOf(TranscriptItem.Message(ChatRow("u1", "user", body = "u", created_at_ms = 10)), group,
            TranscriptItem.Message(ChatRow("a1", "assistant", body = "a", created_at_ms = 60)))
        val chip = ruleChipsIn(items, labels).single()
        val merged = mergeInlineAt(items, listOf(InlineAt(TranscriptItem.Extra("rule:" + chip.rowId) {}, afterRowId = chip.rowId, atMs = chip.atMs)))
        assertEquals(listOf("r:u1", group.key, "rule:t1", "r:a1"), merged.map { it.key })
    }

    @Test fun sessionMapsRuleAndCommitmentWritesToTheirEvents() = runBlocking {
        val core = object : CompanionCore {
            override val views = MutableStateFlow<Map<String, JsonElement>>(emptyMap())
            override val operations = MutableStateFlow<OperationsQuery?>(null)
            val sent = mutableListOf<Event>()
            override suspend fun query(selector: String) = views.value[selector] ?: error("missing")
            override suspend fun send(event: (Long, Long) -> Event) {
                val e = event(1, 2); sent += e
                val id = when (e) { is EventCompanionRuleUpsert -> e.intent_id; is EventCompanionRuleDelete -> e.intent_id
                    is EventCompanionCommitmentUpdate -> e.intent_id; else -> return }
                val failed = e is EventCompanionRuleDelete
                operations.value = OperationsQuery(1, "1", OperationsView(listOf(Operation(id, if (failed) "failed" else "succeeded",
                    if (failed) LocalError(domain = "companion", code = "unsupported", message = "x") else null))), null)
            }
        }
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
        try {
            core.views.value = mapOf(COMPANION_SELECTOR to CoreJson.encodeToJsonElement(CompanionQuery.serializer(), CompanionQuery(1, "1",
                CompanionView(loaded = true, can_edit = true, companions = listOf(CompanionEntry("a", "Juniper")), crew = CompanionCrew()), null)),
                "companion_rules" to CoreJson.encodeToJsonElement(CompanionRulesQuery.serializer(), CompanionRulesQuery(1, "1",
                    CompanionRulesView(companion_id = "a", loaded = true, rules = listOf(rule("rule_1", CompanionRuleScope.`global`))), null)))
            val session = CompanionSession(core, scope)
            assertEquals("rule_1", session.rules.value?.rules?.single()?.id)
            val draft = RuleDraft(scope = CompanionRuleScope.`thread`, workspaceId = "w1", threadId = "t1", text = " no crew link\n", noLink = true)
            assertEquals(CompanionSave.Saved(), session.upsertRule("a", draft))
            val up = core.sent.filterIsInstance<EventCompanionRuleUpsert>().single()
            assertEquals("thread", up.scope); assertEquals("w1", up.workspace_id); assertEquals("t1", up.thread_id)
            assertEquals("no crew link", up.text); assertEquals(true, up.no_link); assertNull(up.id)
            session.upsertRule("a", RuleDraft(id = "rule_1", workspaceId = "w1", text = "x"))
            val global = core.sent.filterIsInstance<EventCompanionRuleUpsert>().last()
            assertNull(global.workspace_id); assertEquals("rule_1", global.id)
            val failed = session.deleteRule("a", "rule_1") as CompanionSave.Failed
            assertEquals("Update verde on your computer to use companion rules.", failed.message)
            assertEquals(CompanionSave.Saved(), session.updateCommitment("a", "cmt_1", CompanionCommitmentStatus.`done`))
            assertEquals("done", core.sent.filterIsInstance<EventCompanionCommitmentUpdate>().single().status)
        } finally { scope.cancel() }
    }
}

package dev.verdeai.app

import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import dev.verdeai.core.*
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.time.LocalDate
import java.time.ZoneOffset

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class RoutineDetailTest {
    @get:Rule val compose = createComposeRule()

    private val utc = ZoneOffset.UTC
    // Sunday 18 October 2026, 10:00 UTC.
    private val now = LocalDate.of(2026, 10, 18).atTime(10, 0).toInstant(utc).toEpochMilli()
    private val hour = 3_600_000L
    private val companion = CompanionEntry(id = "cmp_1", name = "Juniper", workspace_id = "ws_home", thread_id = "t_juniper")
    private val home = scheduleHome(companion)

    private fun routine(
        id: String = "sch_1",
        name: String = "Verde morning brief",
        prompt: String = "Summarize overnight PRs, failing CI, and open decisions.",
        enabled: Boolean = true,
        targetKind: String = "thread",
        targetWs: String = "ws_home",
        targetThread: String = "t_juniper",
        parentThread: String = "t_juniper",
        lastStatus: String? = "ok",
        lastRunMs: Long? = now - 2 * hour,
        lastError: String? = null,
        lastThreadId: String = "t_juniper",
        runCount: Long = 4L,
    ) = ScheduleEntry(
        id = id,
        name = name,
        prompt = prompt,
        target_kind = targetKind,
        target_workspace_id = targetWs,
        target_thread_id = targetThread,
        repeat_kind = "daily",
        repeat_time = "09:00",
        repeat_weekdays = listOf(1, 2, 3, 4, 5),
        enabled = enabled,
        parent_workspace_id = "ws_home",
        parent_thread_id = parentThread,
        next_run_ms = now + 23 * hour,
        last_run_ms = lastRunMs,
        last_status = lastStatus,
        last_error = lastError,
        last_thread_id = lastThreadId,
        run_count = runCount,
    )

    @Test fun companionRoutinesFiltersToTargetOrParentThread() {
        val targetMatch = routine(id = "a", targetThread = "t_juniper", parentThread = "")
        val parentMatch = routine(id = "b", targetThread = "t_other", parentThread = "t_juniper")
        val unrelated = routine(id = "c", targetThread = "t_other", parentThread = "t_other")
        assertEquals(listOf("a", "b"), companionRoutines(listOf(targetMatch, parentMatch, unrelated), "t_juniper").map { it.id })
        assertTrue(companionRoutines(listOf(targetMatch), "").isEmpty())
    }

    @Test fun nextRunDetailAndTargetsFormatCleanly() {
        val r = routine()
        assertEquals("Next in 23h · Tomorrow 09:00", nextRunDetailLabel(r, now, utc))
        assertEquals("Paused", nextRunDetailLabel(r.copy(enabled = false), now, utc))
        assertEquals("Not scheduled", nextRunDetailLabel(r.copy(next_run_ms = null), now, utc))
        assertEquals("Due now", nextRunDetailLabel(r.copy(next_run_ms = now - 1000), now, utc))

        val labels = mapOf("ws_home" to "Home", "ws_api" to "API")
        assertEquals("Juniper's chat", routineTargetLabel(r, home, labels::get))
        assertEquals(
            "\u201CRelease checklist\u201D in API",
            routineTargetLabel(
                r.copy(target_workspace_id = "ws_api", target_thread_id = "t_rel"),
                home,
                labels::get,
                threadTitle = { ws, tid -> if (ws == "ws_api" && tid == "t_rel") "Release checklist" else null },
            ),
        )
        assertEquals(
            "New chat in API · Claude · opus",
            routineTargetLabel(
                r.copy(target_kind = "new_chat", target_workspace_id = "ws_api", target_thread_id = "", target_provider = "claude", target_model = "opus"),
                home,
                labels::get,
            ),
        )
        assertEquals("ws_home" to "t_juniper", routineTargetChat(r))
        assertNull(routineTargetChat(r.copy(target_kind = "new_chat")))
    }

    @Test fun recentRunsFilterByRoutineIdAndDeduplicateLastRun() {
        val r = routine(id = "sch_1", lastRunMs = now - 5_000)
        val events = listOf(
            CompanionActivityEvent(ts_ms = now - 10_000, kind = "routine_run", summary = "Morning brief sent", thread_id = "t_run_1", workspace_id = "", routine_id = "sch_1", outcome = "ok"),
            CompanionActivityEvent(ts_ms = now - 2 * hour, kind = "routine_run", summary = "Other routine", thread_id = "t_other", workspace_id = "ws_home", routine_id = "sch_2", outcome = "ok"),
            CompanionActivityEvent(ts_ms = now - 3 * hour, kind = "chat_opened", summary = "Opened chat", thread_id = "t_chat", workspace_id = "ws_home", routine_id = "sch_1", outcome = ""),
        )
        // Same thread within 60s of last_run_ms is deduplicated.
        val deduped = routineRecentRuns(r, events, ScheduleRun("i1", "sch_1", "ws_home", "t_run_1", "turn_1"))
        assertEquals(1, deduped.size)
        assertEquals("ws_home", deduped[0].workspaceId)
        assertEquals("t_run_1", deduped[0].threadId)

        // A brand-new Run now on a different thread is prepended.
        val withNew = routineRecentRuns(r, events, ScheduleRun("i2", "sch_1", "ws_home", "t_run_new", "turn_2"))
        assertEquals(listOf("t_run_new", "t_run_1"), withNew.map { it.threadId })
        assertEquals("turn_2", withNew[0].turnId)
    }

    @Test fun tappingRoutineRowOpensDetailWhileSwitchTogglesEnabled() {
        val r = routine()
        val ui = ScheduleUiState(view = SchedulesView(loaded = true, can_edit = true, now_ms = now, schedules = listOf(r)))
        var opened: String? = null
        var toggled: Pair<String, Boolean>? = null

        compose.setContent {
            VerdeTheme {
                RoutinesList(
                    schedules = listOf(r),
                    state = ui,
                    now = now,
                    canEdit = true,
                    companionName = "Juniper",
                    onSelect = { opened = it.id },
                    onEnabled = { entry, on -> toggled = entry.id to on },
                    onManage = {},
                )
            }
        }

        // Tapping the row opens detail without toggling.
        compose.onNodeWithTag("companion-routine-row-sch_1").performClick()
        assertEquals("sch_1", opened)
        assertNull(toggled)

        // Toggling the switch toggles enabled without re-opening detail.
        opened = null
        compose.onNodeWithTag("companion-routine-switch-sch_1").performClick()
        assertNull(opened)
        assertEquals("sch_1" to false, toggled)
    }

    @Test fun routineDetailShowsFieldsAndWiresAllActions() {
        val r = routine(lastStatus = "failed", lastError = "Provider timed out")
        val ui = ScheduleUiState(view = SchedulesView(loaded = true, can_edit = true, now_ms = now, schedules = listOf(r)))
        val activity = listOf(
            CompanionActivityEvent(ts_ms = now - hour, kind = "routine_run", summary = "Morning brief ran", thread_id = "t_run_99", workspace_id = "ws_home", routine_id = "sch_1", outcome = "ok"),
        )
        var backClicked = false
        var runClicked = false
        var editClicked = false
        var deleted = false
        var toggledTo: Boolean? = null
        var openedChat: Pair<String, String>? = null

        compose.setContent {
            VerdeTheme {
                RoutineDetailScreen(
                    entry = r,
                    state = ui,
                    active = companion,
                    browse = BrowseState(),
                    activity = activity,
                    onBack = { backClicked = true },
                    onEnabled = { toggledTo = it },
                    onRun = { runClicked = true },
                    onEdit = { editClicked = true },
                    onDelete = { deleted = true },
                    onOpenChat = { ws, tid -> openedChat = ws to tid },
                )
            }
        }

        compose.onNodeWithTag("routine-detail-title").assertTextEquals("Verde morning brief")
        compose.onNodeWithTag("routine-detail-status").assertTextEquals("Enabled")
        compose.onNodeWithTag("routine-detail-prompt").assertTextEquals(r.prompt)
        compose.onNodeWithTag("routine-detail-schedule").assertTextEquals("Weekdays at 09:00")
        compose.onNodeWithTag("routine-detail-target").assertTextEquals("Juniper's chat")
        compose.onNodeWithTag("routine-detail-last-error").assertTextEquals("Provider timed out")

        compose.onNodeWithTag("routine-detail-switch").performClick()
        assertEquals(false, toggledTo)

        compose.onNodeWithTag("routine-detail-run").performClick()
        assertTrue(runClicked)

        compose.onNodeWithTag("routine-detail-edit").performClick()
        assertTrue(editClicked)

        compose.onNodeWithTag("routine-recent-run-0").performScrollTo().performClick()
        assertEquals("ws_home" to "t_run_99", openedChat)

        compose.onNodeWithTag("routine-detail-delete").performScrollTo().performClick()
        assertFalse(deleted)
        compose.onNodeWithTag("routine-detail-confirm-delete").performClick()
        assertTrue(deleted)

        compose.onNodeWithTag("routine-detail-back").performClick()
        assertTrue(backClicked)
    }
}

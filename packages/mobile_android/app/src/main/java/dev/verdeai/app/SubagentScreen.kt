package dev.verdeai.app

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.viewmodel.compose.viewModel
import androidx.lifecycle.viewmodel.initializer
import androidx.lifecycle.viewmodel.viewModelFactory
import dev.verdeai.core.*
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.decodeFromJsonElement

internal fun encodeSubagentRefs(refs: List<String>): String =
    JsonArray(refs.map(::JsonPrimitive)).toString()

internal fun decodeSubagentRefs(raw: String): List<String> = try {
    CoreJson.decodeFromString<List<String>>(raw).filter { it.isNotEmpty() }
} catch (_: Exception) {
    if (raw.isNotEmpty()) listOf(raw) else emptyList()
}

/**
 * Navigation entry for a provider subagent's read-only transcript view.
 * Shares the parent thread's [TranscriptModel] so live streaming (`chat.turn.tail`) stays active
 * while viewing the child, and popping back restores the parent's scroll position.
 */
@Composable
internal fun SubagentRoute(
    hosts: HostsModel,
    browse: BrowseModel,
    workspaceId: String,
    threadId: String,
    refs: List<String>,
    hostId: String? = null,
    onCitation: (FileCitation) -> Unit = {},
    onMention: (MentionRef) -> Unit = {},
    onOpenSubagent: ((List<String>) -> Unit)? = null,
    onBack: () -> Unit,
) {
    val browseState by browse.state.collectAsState()
    val targetHost = hostId?.takeIf { it.isNotEmpty() } ?: browseState.hostId
    LaunchedEffect(hostId) {
        if (!hostId.isNullOrEmpty() && hosts.state.value.active != hostId) {
            hosts.select(hostId)
        }
    }
    val model: TranscriptModel = viewModel(
        key = "transcript:${targetHost}:$workspaceId:$threadId",
        factory = viewModelFactory {
            initializer {
                TranscriptModel(hosts, browse.state, workspaceId, threadId, targetHostId = hostId?.takeIf { it.isNotEmpty() }, directRender = JniCoreBridge::renderQuery)
            }
        },
    )
    val state by model.state.collectAsState()
    ChatVisibility(model)
    var view by remember(workspaceId, threadId, refs) { mutableStateOf<ChatSubagentView?>(null) }
    // Re-query `client_core` whenever the parent thread updates (including live tail chunks).
    LaunchedEffect(model, state.thread, state.turn, refs) {
        val next = model.querySubagent(refs)
        if (next != null) view = next
    }
    SubagentScreen(
        view = view,
        model = model,
        state = state,
        onBack = onBack,
        onCitation = onCitation,
        onMention = onMention,
        onOpenNestedSubagent = onOpenSubagent?.let { open -> { nestedRef -> open(refs + nestedRef) } },
        refs = refs,
    )
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun SubagentScreen(
    view: ChatSubagentView?,
    model: TranscriptModel,
    state: TranscriptState,
    onBack: () -> Unit,
    onCitation: (FileCitation) -> Unit = {},
    onMention: (MentionRef) -> Unit = {},
    onOpenNestedSubagent: ((String) -> Unit)? = null,
    refs: List<String> = emptyList(),
) {
    val colors = MaterialTheme.colorScheme
    val title = view?.title?.takeIf { it.isNotBlank() } ?: "Subagent"
    val running = view?.running == true
    val status = view?.status ?: "unknown"
    val statusLabel = view?.status_label ?: if (running) "Running" else "Done"
    val syntheticThread = remember(view, state.thread) {
        view?.takeIf { it.found }?.let { sub ->
            val parentSummary = state.thread?.thread ?: ThreadSummary(
                workspace_id = model.workspaceId,
                thread_id = model.threadId,
                title = sub.title,
                provider = "",
                model = "",
                cwd = "",
                open = false,
                archived = false,
                status = if (sub.running) "running" else "idle",
                last_activity_at_ms = 0L,
                history_bucket = "",
            )
            ChatThreadView(
                thread = parentSummary.copy(title = sub.title),
                rows = sub.rows,
                page = ChatPage(has_older = false, cursor = null, loading = false),
                turn = if (sub.running) state.turn else null,
                approval = null,
                usage = null,
                stale = state.thread?.stale == true,
                error = null,
            )
        }
    }
    val items = remember(syntheticThread) {
        withSkillUses(syntheticThread?.let(::transcriptItems).orEmpty(), model.mediaOrigin.hostId, model.workspaceId, model.threadId)
    }
    val listState = remember(state, syntheticThread) {
        state.copy(
            thread = syntheticThread,
            inbox = null,
            openQuestions = emptyList(),
            resolvedQuestions = emptyList(),
            recentlyResolvedQuestions = emptyList(),
        )
    }
    val now = rememberNow(running && state.turn?.started_at_ms != null)
    val context = TranscriptContext(
        model = model,
        now = now,
        onCitation = onCitation,
        turnStartedAt = if (running) state.turn?.started_at_ms else null,
        onOpenSubagent = onOpenNestedSubagent,
        onMention = onMention,
    )

    val localFind = remember(model, refs) { LocalChatFind() }
    val covered = LocalAppLocked.current
    val find = localFind.view(view?.rows.orEmpty())
    var findFocus by remember(model, refs) { mutableIntStateOf(0) }
    val openFind = { localFind.open(); findFocus += 1 }
    ClearChatFindOnLock(localFind.active, localFind::close)

    Column(Modifier.fillMaxSize().background(colors.background)
        .chatFindKeys(localFind.active, openFind, localFind::close, enabled = !covered && view?.found == true)) {
        // Header: always shows Back (in both narrow phone and foldable/tablet two-pane),
        // subagent title/description, and a Running/Done status badge.
        TopAppBar(
            colors = TopAppBarDefaults.topAppBarColors(
                containerColor = colors.primary.copy(alpha = 0.08f),
            ),
            navigationIcon = {
                IconButton(onClick = onBack, modifier = Modifier.minimumInteractiveComponentSize()) {
                    Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = "Back")
                }
            },
            actions = {
                ChatFindButton(openFind, enabled = view?.found == true)
                LocalNeedsYou.current?.let { NeedsYouButton(it) }
            },
            title = {
                Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                    Text(
                        title,
                        style = MaterialTheme.typography.titleSmall.copy(fontWeight = FontWeight.SemiBold),
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        Text(
                            "Subagent",
                            style = MaterialTheme.typography.labelSmall,
                            color = colors.primary,
                            fontWeight = FontWeight.Medium,
                        )
                        SubagentStatusBadge(status = status, label = statusLabel, running = running)
                    }
                }
            },
        )
        HorizontalDivider(color = colors.primary.copy(alpha = 0.22f))
        if (find != null && !covered) ChatFindBar(find, findFocus, localFind::update,
            { direction -> localFind.step(direction, view?.rows.orEmpty()) }, localFind::close)

        Box(Modifier.weight(1f).fillMaxWidth()) {
            when {
                view == null -> {
                    Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                        CircularProgressIndicator(Modifier.size(28.dp), strokeWidth = 2.5.dp)
                    }
                }
                !view.found -> {
                    Box(Modifier.fillMaxSize().padding(24.dp), contentAlignment = Alignment.Center) {
                        Text(
                            "Subagent transcript is not available.",
                            style = MaterialTheme.typography.bodyMedium,
                            color = colors.onSurfaceVariant,
                        )
                    }
                }
                else -> {
                    TranscriptList(
                        items = items,
                        state = listState,
                        ctx = context,
                        renderers = TranscriptRenderers.Default,
                        // Child rows are numbered, so each subagent keeps its own opened cards.
                        cardView = refs, find = find,
                    )
                }
            }
        }

        // Read-only footer matching desktop's subagent composer banner.
        Surface(
            modifier = Modifier.fillMaxWidth().navigationBarsPadding(),
            color = colors.primary.copy(alpha = 0.06f),
        ) {
            Column(
                Modifier.fillMaxWidth()
                    .border(width = 0.5.dp, color = colors.primary.copy(alpha = 0.2f))
                    .padding(horizontal = 16.dp, vertical = 10.dp),
                verticalArrangement = Arrangement.spacedBy(2.dp),
            ) {
                Text(
                    "Read-only subagent",
                    style = MaterialTheme.typography.labelMedium.copy(fontWeight = FontWeight.SemiBold),
                    color = colors.onSurface,
                )
                Text(
                    "Continue the work in the parent chat.",
                    style = MaterialTheme.typography.bodySmall,
                    color = colors.onSurfaceVariant,
                )
            }
        }
    }
}

@Composable
internal fun SubagentStatusBadge(status: String, label: String, running: Boolean) {
    val colors = MaterialTheme.colorScheme
    val tint = when {
        running -> colors.primary
        status == "failed" -> colors.error
        status == "aborted" || status == "unknown" -> colors.onSurfaceVariant
        else -> colors.primary
    }
    val shape = RoundedCornerShape(999.dp)
    Row(
        modifier = Modifier
            .background(tint.copy(alpha = 0.14f), shape)
            .padding(horizontal = 7.dp, vertical = 2.dp)
            .semantics { contentDescription = "Status: $label" },
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        if (running) RunningDot(tint)
        Text(
            label,
            style = MaterialTheme.typography.labelSmall.copy(fontWeight = FontWeight.Medium),
            color = tint,
            maxLines = 1,
        )
    }
}

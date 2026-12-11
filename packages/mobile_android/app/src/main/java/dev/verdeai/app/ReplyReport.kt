package dev.verdeai.app

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.DialogProperties
import java.util.UUID
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONObject

private const val maxReportLength = 1000
private const val reportUrl = "https://reports.verdeai.dev/v1/reply"
internal const val VERDE_PRIVACY_URL = "https://verdeai.dev/privacy"
private val reportSecrets = Regex(
    """-----BEGIN [A-Z ]*PRIVATE KEY-----|\bBearer\s+[A-Za-z0-9._~-]{8,}|\b(?:sk-(?:proj-)?|gh[pousr]_|github_pat_|xai-|AIza)[A-Za-z0-9_-]{12,}|\beyJ[A-Za-z0-9_-]+\.eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+|\bverde://pair\b|https?://[^\s<>]*(?:[?&](?:grant|token|code)=|/pair(?:[/?#]|$))""",
    RegexOption.IGNORE_CASE,
)

private data class ReplyReport(val excerpt: String, val id: String = UUID.randomUUID().toString())

private object ReplyReportSender {
    private val http = OkHttpClient.Builder()
        .followRedirects(false)
        .retryOnConnectionFailure(false)
        .callTimeout(20, TimeUnit.SECONDS)
        .build()

    suspend fun send(report: ReplyReport): String? = withContext(Dispatchers.IO) {
        try {
            val body = JSONObject().put("id", report.id).put("excerpt", report.excerpt).toString()
            val request = Request.Builder().url(reportUrl)
                .post(body.toRequestBody("application/json".toMediaType()))
                .build()
            http.newCall(request).execute().use { response ->
                when {
                    response.code == 200 && JSONObject(response.body?.string().orEmpty()).optString("outcome") == "sent" -> null
                    response.code == 429 -> "Too many reports right now. Try again later."
                    response.code == 400 -> "This report was rejected. Remove private details or credentials, then try again."
                    else -> "Verde couldn’t confirm delivery. You can try again with the same report."
                }
            }
        } catch (_: java.io.IOException) {
            "Verde couldn’t confirm delivery. Check your connection and try again."
        } catch (_: org.json.JSONException) {
            "Verde couldn’t confirm delivery. You can try again with the same report."
        }
    }
}

@Composable
internal fun ReplyReportDialog(onDismiss: () -> Unit) {
    val scope = rememberCoroutineScope()
    val links = LocalUriHandler.current
    var text by remember { mutableStateOf("") }
    var report by remember { mutableStateOf<ReplyReport?>(null) }
    var reviewing by remember { mutableStateOf(false) }
    var sending by remember { mutableStateOf(false) }
    var sent by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    val excerpt = text.trim()
    AlertDialog(
        onDismissRequest = { if (!sending) onDismiss() },
        properties = DialogProperties(dismissOnBackPress = !sending, dismissOnClickOutside = false),
        title = { Text(if (reviewing && !sent) "Preview report" else "Report a reply") },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                when {
                    sent -> Text("Report sent to the Verde team.")
                    reviewing -> {
                        Text("Only the text below will be sent to the Verde team for review.")
                        SelectionContainer { Text(report?.excerpt.orEmpty()) }
                    }
                    else -> {
                        Text("Paste a short excerpt or describe the AI reply you want to report, including a spoken reply.")
                        OutlinedTextField(
                            value = text,
                            onValueChange = { text = it; error = null },
                            modifier = Modifier.fillMaxWidth(),
                            minLines = 3,
                            maxLines = 6,
                            label = { Text("Reply excerpt or description") },
                            supportingText = { Text("${excerpt.length} / $maxReportLength") },
                        )
                        Text("Leave out passwords, API keys, pairing links and private workspace details.")
                    }
                }
                if (!sent) {
                    error?.let { SelectionContainer { Text(it, color = MaterialTheme.colorScheme.error) } }
                    TextButton(onClick = { links.openUri(VERDE_PRIVACY_URL) }, enabled = !sending) { Text("Privacy policy") }
                }
            }
        },
        dismissButton = {
            if (!sent) {
                TextButton(enabled = !sending, onClick = {
                    if (reviewing) {
                        reviewing = false
                        error = null
                    } else onDismiss()
                }) { Text(if (reviewing) "Edit" else "Cancel") }
            }
        },
        confirmButton = {
            when {
                sent -> TextButton(onClick = onDismiss) { Text("Done") }
                reviewing -> TextButton(enabled = !sending, onClick = {
                    val pending = report ?: return@TextButton
                    error = null
                    sending = true
                    scope.launch {
                        error = ReplyReportSender.send(pending)
                        sent = error == null
                        sending = false
                    }
                }) { Text(if (sending) "Sending…" else "Send report") }
                else -> TextButton(enabled = excerpt.isNotEmpty() && excerpt.length <= maxReportLength, onClick = {
                    if (reportSecrets.containsMatchIn(excerpt)) {
                        error = "Remove credentials and pairing links before sending."
                        return@TextButton
                    }
                    if (report?.excerpt != excerpt) report = ReplyReport(excerpt)
                    reviewing = true
                }) { Text("Preview report") }
            }
        },
    )
}

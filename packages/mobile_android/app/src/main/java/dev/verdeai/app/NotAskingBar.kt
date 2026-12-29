package dev.verdeai.app

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp

internal const val NOT_ASKING_BAR = "not-asking-bar"
internal const val NOT_ASKING_BUTTON = "not-asking-button"
internal const val NOT_ASKING_LABEL = "Not asking"
internal const val ASK_AGAIN_LABEL = "Ask again"

/**
 * Persistent line above the composer while covered actions run without asking for the rest of
 * this turn. Shown on limited devices as well; "Ask again" takes effect immediately.
 */
@Composable
internal fun NotAskingBar(onAskAgain: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    val shape = RoundedCornerShape(10.dp)
    Row(
        Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 4.dp).heightIn(min = 48.dp)
            .clip(shape).background(VerdeColors.Panel, shape).border(1.dp, colors.outlineVariant, shape)
            .padding(start = 16.dp, end = 4.dp).testTag(NOT_ASKING_BAR),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        Text(
            "$NOT_ASKING_LABEL \u00b7",
            style = MaterialTheme.typography.labelMedium,
            color = colors.onSurfaceVariant,
        )
        NamedButton(
            label = ASK_AGAIN_LABEL,
            onClick = onAskAgain,
            modifier = Modifier.heightIn(min = 48.dp).testTag(NOT_ASKING_BUTTON),
            container = null,
            content = colors.primary,
            padding = PaddingValues(horizontal = 8.dp),
        ) {
            Text(ASK_AGAIN_LABEL, style = MaterialTheme.typography.labelLarge, fontWeight = FontWeight.SemiBold)
        }
    }
}

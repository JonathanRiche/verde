package dev.verdeai.app

import android.content.Context
import androidx.activity.ComponentActivity
import androidx.activity.SystemBarStyle
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowRight
import androidx.compose.ui.semantics.semantics
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.selection.toggleable
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.unit.dp

internal enum class AppearanceMode(val label: String, val themeId: String? = null) {
    SYSTEM("System"), LIGHT("Light"), DARK("Dark"),
    TOKYO_NIGHT("Tokyo Night", "tokyo-night"), CATPPUCCIN("Catppuccin", "catppuccin"),
    CATPPUCCIN_LATTE("Catppuccin Latte", "catppuccin-latte"), GRUVBOX("Gruvbox", "gruvbox"),
    KANAGAWA("Kanagawa", "kanagawa"), MATTE_BLACK("Matte Black", "matte-black"),
    OSAKA_JADE("Osaka Jade", "osaka-jade"), RISTRETTO("Ristretto", "ristretto");
}

/** A device-local preference: changing a host must never change the phone's theme. */
internal class AppearanceSettings(context: Context) {
    private val themes = bundledThemes(context).mapValues { it.value.palette() }
    private val preferences = context.applicationContext.getSharedPreferences("appearance", Context.MODE_PRIVATE)
    var mode by mutableStateOf(AppearanceMode.entries.find { it.name == preferences.getString("theme", null) } ?: AppearanceMode.SYSTEM)
        private set

    fun palette(systemDark: Boolean, mode: AppearanceMode = this.mode): VerdePalette = when (mode) {
        AppearanceMode.SYSTEM -> if (systemDark) DarkPalette else LightPalette
        AppearanceMode.LIGHT -> LightPalette
        AppearanceMode.DARK -> DarkPalette
        else -> themes.getValue(requireNotNull(mode.themeId))
    }

    fun select(mode: AppearanceMode) {
        this.mode = mode
        preferences.edit().putString("theme", mode.name).apply()
    }

    /** `companions.show_companion_entry_points`: the drawer's Companions row and Home's first-companion card. */
    var companionShortcuts by mutableStateOf(preferences.getBoolean(COMPANION_SHORTCUTS, true))
        private set

    fun chooseCompanionShortcuts(on: Boolean) {
        companionShortcuts = on
        preferences.edit().putBoolean(COMPANION_SHORTCUTS, on).apply()
    }

    /** R3/R4 `companions.show_companion_header_scope`: the "↔ scope" pill in the companion header (default off). */
    var companionHeaderScope by mutableStateOf(preferences.getBoolean(COMPANION_HEADER_SCOPE, false))
        private set

    fun chooseCompanionHeaderScope(on: Boolean) {
        companionHeaderScope = on
        preferences.edit().putBoolean(COMPANION_HEADER_SCOPE, on).apply()
    }

    /** `companions.match_theme_colors` (contract §5): when off, companions set to Auto use Original colors. */
    var companionMatchTheme by mutableStateOf(preferences.getBoolean(COMPANION_MATCH_THEME, true))
        private set
    /** `companions.reduce_motion`: still poses; the system's "Remove animations" also forces it. */
    var companionReduceMotion by mutableStateOf(preferences.getBoolean(COMPANION_REDUCE_MOTION, false))
        private set

    fun chooseCompanionMatchTheme(on: Boolean) {
        companionMatchTheme = on
        preferences.edit().putBoolean(COMPANION_MATCH_THEME, on).apply()
    }

    fun chooseCompanionReduceMotion(on: Boolean) {
        companionReduceMotion = on
        preferences.edit().putBoolean(COMPANION_REDUCE_MOTION, on).apply()
    }

    companion object {
        const val COMPANION_SHORTCUTS = "companions.show_companion_entry_points"
        const val COMPANION_HEADER_SCOPE = "companions.show_companion_header_scope"
        const val COMPANION_MATCH_THEME = "companions.match_theme_colors"
        const val COMPANION_REDUCE_MOTION = "companions.reduce_motion"
    }
}

internal val LocalAppearanceSettings = staticCompositionLocalOf<AppearanceSettings?> { null }

@Composable
internal fun AppearanceSystemBars() {
    val activity = LocalContext.current as? ComponentActivity ?: return
    val dark = VerdeColors.dark
    SideEffect {
        activity.enableEdgeToEdge(
            statusBarStyle = SystemBarStyle.auto(android.graphics.Color.TRANSPARENT, android.graphics.Color.TRANSPARENT) { dark },
            navigationBarStyle = SystemBarStyle.auto(android.graphics.Color.TRANSPARENT, android.graphics.Color.TRANSPARENT) { dark },
        )
    }
}

@Composable
internal fun AppearanceSettingsSection() {
    val settings = LocalAppearanceSettings.current ?: return
    VerdeSection("Appearance")
    var choosing by remember { mutableStateOf(false) }
    // A standard two-line row: Theme and its value, the palette as trailing preview.
    Row(Modifier.fillMaxWidth().heightIn(min = 56.dp).clickable(role = Role.Button, onClickLabel = "Change theme") { choosing = true }
        .nameOnly("Theme, ${settings.mode.label}").padding(vertical = 8.dp).testTag("appearance-theme-picker"),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Text("Theme", style = MaterialTheme.typography.bodyLarge)
            Text(settings.mode.label, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.primary)
        }
        ThemeSwatch(VerdeColors)
        Icon(androidx.compose.material.icons.Icons.AutoMirrored.Filled.KeyboardArrowRight, contentDescription = null,
            tint = MaterialTheme.colorScheme.onSurfaceVariant)
    }
    Text(themeHelperText(settings.mode), style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
    if (choosing) AlertDialog(onDismissRequest = { choosing = false }, title = { LiveOverModal(); Text("Theme") },
        text = {
            LazyColumn(Modifier.heightIn(max = 420.dp).testTag("appearance-theme-list").selectableGroup()) {
                items(AppearanceMode.entries, key = { it.name }) { mode ->
                    Row(Modifier.fillMaxWidth().selectable(selected = settings.mode == mode, role = Role.RadioButton,
                        onClick = { settings.select(mode); choosing = false }).nameOnly(mode.label).heightIn(min = 48.dp).padding(vertical = 4.dp),
                        verticalAlignment = Alignment.CenterVertically) {
                        RadioButton(selected = settings.mode == mode, onClick = null)
                        Text(mode.label, Modifier.weight(1f).padding(horizontal = 8.dp))
                        ThemeSwatch(settings.palette(androidx.compose.foundation.isSystemInDarkTheme(), mode))
                    }
                }
            }
        }, confirmButton = { TextButton(onClick = { choosing = false }) { Text("Done") } })
    CompanionAppearancePrefs(settings)
}

/** Settings › Appearance › Companions: the two global companion prefs (contract §5). */
@Composable
internal fun CompanionAppearancePrefs(settings: AppearanceSettings) {
    Text("Companions", Modifier.padding(top = 16.dp, bottom = 4.dp), style = MaterialTheme.typography.titleSmall)
    PrefSwitch("Show Companions shortcuts",
        "A Companions row at the top of the workspace list, and a card on Home until you create one. The companion bubble stays either way.",
        settings.companionShortcuts, "companion-shortcuts", settings::chooseCompanionShortcuts)
    CompanionBubbleSetting()
    PrefSwitch("Show workspace scope in companion header", "The \u2194 All workspaces pill under a companion's name. It's always in the \u22ef menu.",
        settings.companionHeaderScope, "companion-header-scope", settings::chooseCompanionHeaderScope)
    PrefSwitch("Match companion colors to theme",
        "When on, companions set to Auto recolor with your theme. When off, every companion uses its Original colors unless you set a color for it.",
        settings.companionMatchTheme, "companion-match-theme", settings::chooseCompanionMatchTheme)
    PrefSwitch("Reduce companion motion", "Still poses instead of animations. Also follows the system's reduced-motion setting.",
        settings.companionReduceMotion, "companion-reduce-motion", settings::chooseCompanionReduceMotion)
}

@Composable
private fun PrefSwitch(title: String, detail: String, checked: Boolean, tag: String, onChange: (Boolean) -> Unit) {
    Row(Modifier.testTag(tag).fillMaxWidth().heightIn(min = 56.dp).toggleable(checked, role = Role.Switch, onValueChange = onChange)
        .nameOnly("$title, $detail").padding(vertical = 8.dp), verticalAlignment = Alignment.CenterVertically) {
        Column(Modifier.weight(1f).padding(end = 16.dp), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Text(title, style = MaterialTheme.typography.bodyLarge)
            Text(detail, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        Switch(checked = checked, onCheckedChange = null)
    }
}

@Composable
private fun ThemeSwatch(palette: VerdePalette) {
    Row(horizontalArrangement = Arrangement.spacedBy(3.dp)) {
        listOf(palette.Background, palette.Text, palette.Accent).forEach { color ->
            Box(Modifier.size(12.dp).background(color, CircleShape).border(1.dp, MaterialTheme.colorScheme.outlineVariant, CircleShape))
        }
    }
}

/** S8: the helper under Theme describes the current choice. */
internal fun themeHelperText(mode: AppearanceMode): String = when (mode) {
    AppearanceMode.SYSTEM -> "Follows your phone’s Light or Dark appearance automatically."
    AppearanceMode.LIGHT -> "Always light, whatever your phone’s appearance."
    AppearanceMode.DARK -> "Always dark, whatever your phone’s appearance."
    else -> "${mode.label} colours everywhere, whatever your phone’s appearance."
}

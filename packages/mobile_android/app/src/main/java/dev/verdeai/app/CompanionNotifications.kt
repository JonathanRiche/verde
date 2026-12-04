package dev.verdeai.app

import android.content.Context
import android.content.res.Configuration
import android.graphics.Bitmap
import android.util.LruCache
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Canvas
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asAndroidBitmap
import androidx.compose.ui.graphics.drawscope.CanvasDrawScope
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.LayoutDirection
import androidx.core.app.NotificationCompat
import androidx.core.app.Person
import androidx.core.content.pm.ShortcutInfoCompat
import androidx.core.content.pm.ShortcutManagerCompat
import androidx.core.graphics.drawable.IconCompat
import dev.verdeai.core.CoreJson
import dev.verdeai.core.PushNotification
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import java.util.Collections
import java.util.WeakHashMap

/*
 * Companion notifications look like a messaging app's: MessagingStyle with the companion as a
 * Person whose icon is its avatar (drawn offscreen with the CompanionArt scene), the avatar as the
 * large icon, and a long-lived conversation shortcut per companion so Android 11+ files it under
 * Conversations. Anything that fails falls back to the plain notification.
 */

/** The push's `companion` object (R2 push addendum): who the notification is from. */
internal data class PushCompanion(val id: String, val name: String, val look: String = "cubby", val shape: String = "cube",
    val color: String = "auto", val crew: String? = null) {
    val spec get() = AvatarSpec(look, shape, color)
    /** "<Name>" or "<Name> · <crew title>". */
    val title get() = name.trim().ifEmpty { AvatarLook.of(look).label }.let { n -> crew?.takeIf { it.isNotBlank() }?.let { "$n · $it" } ?: n }
}

/** Reads `companion` from an opened push's JSON, leniently; null when absent or unusable. */
internal fun parsePushCompanion(push: JsonElement?): PushCompanion? {
    val c = (push as? JsonObject)?.get("companion") as? JsonObject ?: return null
    fun str(key: String) = (c[key] as? JsonPrimitive)?.takeIf { it.isString }?.content?.trim()?.takeIf { it.isNotEmpty() }
    val id = str("id") ?: return null
    val crew = when (val v = c["crew"]) {
        is JsonPrimitive -> v.takeIf { it.isString }?.content
        is JsonObject -> (v["title"] as? JsonPrimitive)?.takeIf { it.isString }?.content
        else -> null
    }?.trim()?.takeIf { it.isNotEmpty() }
    return PushCompanion(id, str("name").orEmpty(), str("look") ?: "cubby", str("shape") ?: "cube", str("color") ?: "auto", crew)
}

/**
 * The companion each opened push came from. The core's generated `PushNotification` doesn't carry
 * it (yet), so the opener records it here beside the model it returned.
 */
internal object PushCompanions {
    private val byModel: MutableMap<PushNotification, PushCompanion> = Collections.synchronizedMap(WeakHashMap())
    fun record(model: PushNotification, companion: PushCompanion?) { if (companion != null) byModel[model] = companion }
    fun of(model: PushNotification): PushCompanion? = byModel[model]
}

/** Cache key for one rendered avatar: what it wears plus the colours it resolved to. */
internal fun avatarCacheKey(spec: AvatarSpec, palette: AvatarPalette, sizePx: Int): String =
    listOf(AvatarLook.of(spec.look).id, AvatarShape.of(spec.shape).id, spec.color.trim().lowercase(), palette.hashCode(), sizePx).joinToString("|")

/** Offscreen avatars for notifications and shortcuts, drawn with the same scene as the app. */
internal object CompanionAvatarBitmaps {
    const val SIZE_PX = 192
    /** The last styling failure (never logged: it may name the companion); for tests and debugging. */
    @Volatile var lastFailure: Throwable? = null
    private val cache = LruCache<String, Bitmap>(24)

    /** The palette the app would use right now: the saved theme against the system's dark mode, and the color prefs. */
    fun palette(context: Context, spec: AvatarSpec): AvatarPalette {
        val settings = AppearanceSettings(context)
        val dark = (context.resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK) == Configuration.UI_MODE_NIGHT_YES
        return avatarPalette(settings.palette(dark), AvatarLook.of(spec.look), spec.color, settings.companionMatchTheme)
    }

    fun get(context: Context, spec: AvatarSpec, sizePx: Int = SIZE_PX): Bitmap {
        val palette = palette(context, spec)
        val key = avatarCacheKey(spec, palette, sizePx)
        cache.get(key)?.let { return it }
        val scene = buildCompanionScene(AvatarLook.of(spec.look), AvatarShape.of(spec.shape), CompanionState.Idle.pose, palette)
        val image = ImageBitmap(sizePx, sizePx)
        CanvasDrawScope().draw(Density(1f), LayoutDirection.Ltr, Canvas(image), Size(sizePx.toFloat(), sizePx.toFloat())) {
            drawCompanionScene(scene, CompanionState.Idle, null)
        }
        return image.asAndroidBitmap().also { cache.put(key, it) }
    }
}

/** One shortcut per companion and host. */
internal fun companionShortcutId(hostId: String?, companionId: String) = "companion:" + (hostId ?: "") + ":" + companionId

/**
 * Turns [builder] into a companion conversation notification: MessagingStyle from the companion's
 * Person (avatar icon), the avatar as large icon, and the companion's conversation shortcut.
 * Returns false (leaving [builder] as it was) when anything fails.
 */
internal fun applyCompanionStyle(context: Context, builder: NotificationCompat.Builder, model: PushNotification, companion: PushCompanion,
    body: String, openIntent: android.content.Intent, publishShortcut: Boolean = true, title: String = companion.title): Boolean = try {
    val avatar = CompanionAvatarBitmaps.get(context, companion.spec)
    val icon = IconCompat.createWithBitmap(avatar)
    val name = companion.name.ifBlank { AvatarLook.of(companion.look).label }
    val person = Person.Builder().setName(name).setKey("companion:${companion.id}").setIcon(icon).setImportant(true).build()
    val me = Person.Builder().setName("You").build()
    val style = NotificationCompat.MessagingStyle(me)
        .setConversationTitle(title.takeIf { companion.crew != null || title != name })
        .setGroupConversation(false)
        .addMessage(body, System.currentTimeMillis(), person)
    val shortcutId = companionShortcutId(model.host_id, companion.id)
    if (publishShortcut) {
        val shortcut = ShortcutInfoCompat.Builder(context, shortcutId)
            .setShortLabel(name).setLongLabel(name).setIcon(icon).setPerson(person).setLongLived(true)
            .setIntent(openIntent).build()
        ShortcutManagerCompat.pushDynamicShortcut(context, shortcut)
    }
    builder.setStyle(style).setLargeIcon(avatar).setShortcutId(shortcutId).setContentTitle(title)
        .setCategory(NotificationCompat.CATEGORY_MESSAGE)
    true
} catch (e: Throwable) {
    CompanionAvatarBitmaps.lastFailure = e
    false
}

/** Records the companion of an opened push from the core's raw JSON (see [PushCompanions]). */
internal fun recordPushCompanion(model: PushNotification, raw: String) {
    val json = try { CoreJson.parseToJsonElement(raw) } catch (_: Exception) { return }
    PushCompanions.record(model, parsePushCompanion(json))
}

package dev.verdeai.app

import androidx.compose.animation.core.CubicBezierEasing
import androidx.compose.animation.core.Easing
import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.withInfiniteAnimationFrameMillis
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.layout.size
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.RoundRect
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.PathEffect
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.rotate
import androidx.compose.ui.graphics.drawscope.scale
import androidx.compose.ui.graphics.drawscope.translate
import androidx.compose.ui.graphics.drawscope.withTransform
import androidx.compose.ui.graphics.vector.PathParser
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import kotlin.math.PI
import kotlin.math.cos
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sin

/*
 * Companion looks v2, ported from the canonical `mockups/companion-looks.js` (contract §6): the
 * nine looks (Cubby with its 14 shapes first), six states, per-look motion and part animations.
 * Each look builds a small scene graph in SVG view-box units once per (look, shape, pose,
 * palette); animation only changes group transforms at draw time.
 */

// ---- Enums (contract §3; exact strings, picker order) ----

/** [key] is the role a hex `color` pins ("the look's key colour"). */
internal enum class AvatarLook(val id: String, val label: String, val viewBox: FloatArray, val key: KeyRole) {
    Cubby("cubby", "Cubby", floatArrayOf(-1f, 0f, 48f, 51f), KeyRole.Accent),
    Sprout("sprout", "Sprout", floatArrayOf(-1f, -3f, 49f, 53f), KeyRole.Accent),
    Moss("moss", "Moss", floatArrayOf(-3f, -4f, 52f, 54f), KeyRole.Accent),
    Wren("wren", "Wren", floatArrayOf(-1f, -1f, 50f, 51f), KeyRole.Accent),
    Cap("cap", "Cap", floatArrayOf(-2f, -1f, 50f, 51f), KeyRole.Danger),
    Bloom("bloom", "Bloom", floatArrayOf(-2f, -3f, 50f, 53f), KeyRole.Warning),
    Bolt("bolt", "Bolt", floatArrayOf(-1f, 0f, 48f, 50f), KeyRole.Warning),
    Leo("leo", "Leo", floatArrayOf(-1f, -1f, 49f, 51f), KeyRole.Warning),
    Pup("pup", "Pup", floatArrayOf(-2f, -1f, 52f, 51f), KeyRole.Warning);

    companion object {
        /** Unknown values (a newer peer) render as Cubby and never crash. */
        fun of(id: String?): AvatarLook = entries.firstOrNull { it.id == id } ?: Cubby
    }
}

internal enum class KeyRole { Accent, Warning, Danger }

/** Cubby-only shapes; `house` is labelled Pentagon (contract §3). */
internal enum class AvatarShape(val id: String, val label: String) {
    Cube("cube", "Cube"), Circle("circle", "Circle"), Blob("blob", "Blob"), Square("square", "Square"),
    Sparkle("sparkle", "Sparkle"), Clover("clover", "Clover"), Heart("heart", "Heart"), Flower("flower", "Flower"),
    Drop("drop", "Drop"), Pill("pill", "Pill"), Triangle("triangle", "Triangle"), House("house", "Pentagon"),
    Cog("cog", "Cog"), Hexagon("hexagon", "Hexagon");

    companion object { fun of(id: String?): AvatarShape = entries.firstOrNull { it.id == id } ?: Cube }
}

/** Avatar state (contract §3), from real signals only. */
internal enum class CompanionState(val id: String, val label: String) {
    Idle("idle", "idle"), Thinking("thinking", "thinking"), Working("working", "working"),
    Waiting("waiting", "needs you"), Blocked("blocked", "blocked"), Done("done", "done");

    /** The mockup's `POSE` table. */
    val pose: ArtPose get() = when (this) { Waiting -> ArtPose.Approval; Blocked -> ArtPose.Paused; else -> ArtPose.Idle }
}

internal enum class ArtPose { Idle, Approval, Paused }

/** The 12 swatches of the Appearance sheet. */
internal val COMPANION_SWATCHES = listOf("#f4f4f4", "#8b5a2b", "#ff3b3b", "#ff6a00", "#ff9f0a", "#ffd60a",
    "#00c46a", "#00b8a9", "#0a84ff", "#8e5cf7", "#ff3ea5", "#8e8e93")

// ---- Colour (pure, unit tested) ----

/** The roles the looks paint from: the four poles plus accent/warning/danger. */
internal data class AvatarPalette(
    val dark: Color, val light: Color, val muted: Color, val border: Color,
    val accent: Color, val warning: Color, val danger: Color,
)

/** `ORIGINAL` in companion-looks.js: Verde Legacy, pinned. */
internal val ORIGINAL_AVATAR_PALETTE = AvatarPalette(
    dark = Color(0xFF0D1213), light = Color(0xFFF0F0F5), muted = Color(0xFF38393E), border = Color(0xFF375846),
    accent = Color(0xFF50C878), warning = Color(0xFFFBBF24), danger = Color(0xFFFF6464))

/** CSS `color-mix(in srgb, a (1-t), b t)`, premultiplied like the browser. */
internal fun cssMix(a: Color, b: Color, t: Float): Color {
    val alpha = a.alpha * (1 - t) + b.alpha * t
    if (alpha <= 0f) return Color.Transparent
    fun ch(x: Float, y: Float) = ((x * a.alpha) * (1 - t) + (y * b.alpha) * t) / alpha
    return Color(ch(a.red, b.red).coerceIn(0f, 1f), ch(a.green, b.green).coerceIn(0f, 1f), ch(a.blue, b.blue).coerceIn(0f, 1f), alpha.coerceIn(0f, 1f))
}

/** Theme poles (themes.js `apply()`): dark themes use bg/text/panel-muted/border, light themes flip. */
internal fun themeAvatarPalette(p: VerdePalette): AvatarPalette = if (p.dark)
    AvatarPalette(p.Background, p.Text, p.PanelMuted, p.Border, p.Accent, p.Warning, p.Danger)
else AvatarPalette(
    dark = cssMix(p.Text, Color.Black, .25f), light = Color.White, muted = cssMix(p.Text, p.Background, .55f),
    border = cssMix(p.Accent, p.Text, .5f), accent = p.Accent, warning = p.Warning, danger = p.Danger)

/** `#rrggbb` (any case) → colour; null for anything else. */
internal fun parseHexColor(value: String?): Color? {
    val v = value?.trim() ?: return null
    if (!Regex("^#[0-9a-fA-F]{6}$").matches(v)) return null
    return Color(0xFF000000 or v.substring(1).toLong(16))
}

/** What a stored `color` means once the global pref is applied: `auto`, `original` or a lowercase hex. */
internal fun effectiveAvatarColor(color: String?, matchThemeColors: Boolean): String {
    val c = color?.trim()?.lowercase().orEmpty()
    val known = when {
        c == "original" -> "original"
        parseHexColor(c) != null -> c
        else -> "auto" // auto, empty and unknown values from a newer peer
    }
    return if (known == "auto" && !matchThemeColors) "original" else known
}

/** The palette one avatar paints from: theme poles, the Original palette, or the theme with its key role pinned. */
internal fun avatarPalette(theme: VerdePalette, look: AvatarLook, color: String?, matchThemeColors: Boolean): AvatarPalette {
    val effective = effectiveAvatarColor(color, matchThemeColors)
    if (effective == "original") return ORIGINAL_AVATAR_PALETTE
    val base = themeAvatarPalette(theme)
    val hex = parseHexColor(effective) ?: return base
    return when (look.key) {
        KeyRole.Accent -> base.copy(accent = hex)
        KeyRole.Warning -> base.copy(warning = hex)
        KeyRole.Danger -> base.copy(danger = hex)
    }
}

/** "Auto · follows theme", "Original colors", "Custom #ff3b3b" (Appearance sheet caption). */
internal fun avatarColorLabel(color: String?, matchThemeColors: Boolean): String {
    val c = color?.trim()?.lowercase().orEmpty()
    return when {
        c == "original" -> "Original colors"
        parseHexColor(c) != null -> "Custom $c"
        matchThemeColors -> "Auto · follows theme"
        else -> "Auto · Original (theme matching off)"
    }
}

// ---- Scene graph ----

internal sealed interface ArtOp {
    data class Rotate(val deg: Float, val cx: Float = 0f, val cy: Float = 0f) : ArtOp
    data class Translate(val x: Float, val y: Float) : ArtOp
    data class Scale(val sx: Float, val sy: Float) : ArtOp
}

/** The animated parts (CSS classes in companion-looks.js). */
internal enum class ArtPart { Wag, FlapL, FlapR, ToolL, ToolR, SproutLeaves, CubbyHover, CubbyWave, MossGlow, BloomPetals, CapBob }

internal sealed interface ArtNode
internal class ArtDraw(val path: Path, val fill: Color?, val stroke: Color?, val width: Float, val flow: Boolean = false) : ArtNode
internal class ArtGroup(val ops: List<ArtOp>, val origin: Offset?, val part: ArtPart?, val children: List<ArtNode>) : ArtNode

internal class ArtScene(val look: AvatarLook, val nodes: List<ArtNode>)

private data class Pt(val x: Double, val y: Double)
private fun pt(x: Number, y: Number) = Pt(x.toDouble(), y.toDouble())
private data class Circ(val x: Double, val y: Double, val r: Double)
private fun c3(x: Number, y: Number, r: Number) = Circ(x.toDouble(), y.toDouble(), r.toDouble())
private fun r2(v: Double) = Math.round(v * 100.0) / 100.0

/** Builds one look in view-box units; method names and arguments mirror companion-looks.js. */
private class Pen(pal: AvatarPalette) {
    val BG = pal.dark; val TEXT = pal.light; val ACCENT = pal.accent; val WARNING = pal.warning
    val DANGER = pal.danger; val BORDER = pal.border; val MUTED = pal.muted
    val WHITE = Color.White; val BLACK = Color.Black
    val SHADOW = alpha(BLACK, 16)
    private val stack = ArrayList<MutableList<ArtNode>>().apply { add(ArrayList()) }
    val nodes: List<ArtNode> get() = stack.first()

    fun mix(a: Color, b: Color, t: Number) = cssMix(a, b, t.toFloat())
    fun alpha(c: Color, s: Number) = c.copy(alpha = c.alpha * s.toFloat() / 100f)

    private fun add(node: ArtNode) { stack.last().add(node) }
    private fun f(v: Number) = v.toFloat()

    fun ell(cx: Number, cy: Number, rx: Number, ry: Number, fill: Color?, stroke: Color? = null) {
        val p = Path().apply { addOval(Rect(f(cx) - f(rx), f(cy) - f(ry), f(cx) + f(rx), f(cy) + f(ry))) }
        add(ArtDraw(p, fill, stroke, 1f))
    }

    fun path(d: String, fill: Color?, stroke: Color? = null, w: Number = 1, flow: Boolean = false) {
        val p = try { PathParser().parsePathString(d).toPath() } catch (_: Exception) { return }
        add(ArtDraw(p, fill, stroke, f(w).takeIf { it != 0f } ?: 1f, flow))
    }

    fun box(x: Number, y: Number, w: Number, h: Number, r: Number, fill: Color?, stroke: Color? = null) {
        val rx = min(f(r), f(w) / 2f); val ry = min(f(r), f(h) / 2f)
        val p = Path().apply { addRoundRect(RoundRect(Rect(f(x), f(y), f(x) + f(w), f(y) + f(h)), CornerRadius(rx, ry))) }
        add(ArtDraw(p, fill, stroke, 1f))
    }

    private fun polyPath(pts: List<Pt>) = Path().apply {
        pts.forEachIndexed { i, q -> if (i == 0) moveTo(q.x.toFloat(), q.y.toFloat()) else lineTo(q.x.toFloat(), q.y.toFloat()) }
        close()
    }

    fun poly(pts: List<Pt>, fill: Color?, stroke: Color? = null) = add(ArtDraw(polyPath(pts), fill, stroke, 1f))
    /** Rounded polygon: filled and stroked in its own colour with a round join. */
    fun rp(pts: List<Pt>, fill: Color, w: Number) = add(ArtDraw(polyPath(pts), fill, fill, f(w)))

    fun g(vararg ops: ArtOp, origin: Offset? = null, part: ArtPart? = null, body: () -> Unit) {
        stack.add(ArrayList())
        body()
        val children = stack.removeAt(stack.size - 1)
        add(ArtGroup(ops.toList(), origin, part, children))
    }

    fun rot(deg: Number, cx: Number = 0, cy: Number = 0) = ArtOp.Rotate(f(deg), f(cx), f(cy))
    fun tr(x: Number, y: Number) = ArtOp.Translate(f(x), f(y))
    fun sc(x: Number, y: Number) = ArtOp.Scale(f(x), f(y))
    fun o(x: Number, y: Number) = Offset(f(x), f(y))

    /** Cloud of overlapping circles with one shared outline. */
    fun puffs(list: List<Circ>, fill: Color, outline: Color) {
        list.forEach { ell(it.x, it.y, it.r + .9, it.r + .9, outline) }
        list.forEach { ell(it.x, it.y, it.r, it.r, fill) }
    }

    /** Glossy round eye; paused gives a sleepy closed curve, approval shifts the gaze. */
    fun cuteEye(cx: Double, cy: Double, rx: Double, ry: Double, dark: Color, p: ArtPose, gaze: Double? = null) {
        if (p == ArtPose.Paused) { path("M${cx - rx} ${cy + .5} Q $cx ${cy + ry * .9} ${cx + rx} ${cy + .5}", null, dark, 1.4); return }
        val g = if (p == ArtPose.Approval) (gaze ?: 1.0) else 0.0
        ell(cx + g * .4, cy, rx, ry, dark)
        ell(cx - rx * .32 + g, cy - ry * .34, rx * .4, ry * .36, TEXT)
        ell(cx + rx * .38 + g, cy + ry * .38, rx * .18, ry * .16, alpha(TEXT, 80))
    }
    fun cuteEye(cx: Number, cy: Number, rx: Number, ry: Number, dark: Color, p: ArtPose, gaze: Number? = null) =
        cuteEye(cx.toDouble(), cy.toDouble(), rx.toDouble(), ry.toDouble(), dark, p, gaze?.toDouble())
}

// ---- Looks ----

private fun Pen.sprout(p: ArtPose) {
    val pa = p == ArtPose.Paused; val ap = p == ArtPose.Approval; val d = if (pa) 2.2 else 0.0
    val body = mix(ACCENT, TEXT, .16); val bodyHi = mix(ACCENT, TEXT, .4); val bodyOut = mix(ACCENT, BG, .45); val dark = mix(BG, MUTED, .06)
    val leafA = mix(ACCENT, BG, .08); val leafB = mix(ACCENT, TEXT, .12); val vein = alpha(mix(ACCENT, BG, .55), 80); val stem = mix(ACCENT, BG, .25)
    val shell = mix(mix(WARNING, DANGER, .18), mix(TEXT, MUTED, .5), .45); val shellDk = mix(shell, BG, .35); val shellHi = mix(shell, TEXT, .4); val shellOut = mix(shell, BG, .5)
    val root = mix(shell, BG, .2)
    ell(23, 48.4, 16, 2, alpha(BLACK, 26))
    path("M15 45.6 Q 11 47 8.6 46 M31 45.6 Q 35 47.2 37.6 45.8 M20 47 Q 19 49 17.2 49.2", null, root, 1.1)
    path("M37.6 46.6 C 37.4 42.6, 44.6 41.8, 46 45.6 L 44.6 44.8 L 43.2 46.4 L 41.6 45.2 L 40 46.8 Z", shell, shellOut)
    path("M38.8 44.4 Q 40.6 42.8 43 43", null, alpha(shellHi, 80), .7)
    val lr = if (pa) -40 else 0; val rr = if (pa) 40 else 0; val ty = 11 + d
    path("M23 ${ty + 3} Q 22.4 ${ty - 1} 23 ${ty - 4}", null, stem, 2)
    g(origin = o(23, ty - 4), part = ArtPart.SproutLeaves) {
        g(rot(lr, 23, ty - 4)) {
            path("M23 ${ty - 4} C 17.6 ${ty - 2.4}, 10.4 ${ty - 4.4}, 8.6 ${ty - 10.6} C 15.4 ${ty - 12.6}, 21.6 ${ty - 10}, 23 ${ty - 4} Z", leafA, bodyOut)
            path("M22.4 ${ty - 4.6} Q 16.4 ${ty - 6.6} 10.4 ${ty - 9.8}", null, vein, .8)
            path("M18.6 ${ty - 6.2} L 17.2 ${ty - 4.2} M15.2 ${ty - 7.6} L 13.4 ${ty - 6} M18.6 ${ty - 6.2} L 18.4 ${ty - 8.8} M15.2 ${ty - 7.6} L 15.4 ${ty - 10}", null, alpha(vein, 60), .55)
            ell(13.4, ty - 9.4, 2, .7, alpha(WHITE, 24))
        }
        g(rot(rr, 23, ty - 4)) {
            path("M23 ${ty - 4} C 28 ${ty - 4.6}, 35.4 ${ty - 8}, 37 ${ty - 14} C 30.4 ${ty - 15}, 24.6 ${ty - 11}, 23 ${ty - 4} Z", leafB, bodyOut)
            path("M23.6 ${ty - 4.6} Q 29.4 ${ty - 8.6} 35.4 ${ty - 13.2}", null, vein, .8)
            path("M27.8 ${ty - 7.4} L 29.4 ${ty - 5.8} M31.2 ${ty - 10} L 33 ${ty - 9} M27.8 ${ty - 7.4} L 27.4 ${ty - 9.8} M31.2 ${ty - 10} L 30.8 ${ty - 12.4}", null, alpha(vein, 60), .55)
        }
    }
    path("M23 $ty C 33.4 $ty, 37.6 ${ty + 9}, 37.4 ${ty + 18} L 37.4 40 L 8.6 40 L 8.6 ${ty + 18} C 8.4 ${ty + 9}, 12.6 $ty, 23 $ty Z", body, bodyOut)
    path("M11.4 ${ty + 12} C 12 ${ty + 5}, 16 ${ty + 2}, 21 ${ty + 1.6}", null, alpha(bodyHi, 80), 1.8)
    ell(12.6, ty + 15, .8, .8, alpha(WHITE, 40))
    val fy = ty + 12
    cuteEye(17.4, fy, 3, 3.6, dark, p); cuteEye(28.6, fy, 3, 3.6, dark, p)
    ell(13, fy + 4.6, 2.3, 1.3, alpha(DANGER, 40)); ell(33, fy + 4.6, 2.3, 1.3, alpha(DANGER, 40))
    if (pa) path("M21.2 ${fy + 6} Q 23 ${fy + 4.9} 24.8 ${fy + 6}", null, dark, 1.1)
    else path("M20.8 ${fy + 4.6} Q 23 ${fy + 7.2} 25.2 ${fy + 4.6} Q 23 ${fy + 5.6} 20.8 ${fy + 4.6} Z", dark, dark, .8)
    path("M5.6 33.4 L 8.6 30.6 L 11.6 33.8 L 15 30.4 L 18.8 33.6 L 23 30.2 L 27.2 33.6 L 31 30.4 L 34.4 33.8 L 37.4 30.6 L 40.4 33.4 C 41.6 41.4, 35.6 47.4, 23 47.4 C 10.4 47.4, 4.4 41.4, 5.6 33.4 Z", shell, shellOut)
    path("M7.4 38 C 8.4 43.4, 13.6 46, 19 46.4", null, alpha(shellHi, 70), 1.4)
    path("M36.6 37 C 36 42, 32.4 45, 28 46", null, alpha(shellDk, 70), 1.6)
    for (s in listOf(c3(12.6, 37.6, .7), c3(17.6, 40.4, .55), c3(26.6, 38.4, .65), c3(31.8, 41.2, .7), c3(21.6, 44, .5), c3(35, 36.6, .5), c3(10.6, 42, .5)))
        ell(s.x, s.y, s.r, s.r * .8, alpha(shellDk, 80))
    path("M9.4 32.4 C 6.4 31.2, 5 33.2, 6.6 35.2 C 8.4 36, 10.6 35, 11.4 33.4 Z", leafB, bodyOut)
    if (ap) g(origin = o(35, 31), part = ArtPart.CubbyWave) { path("M35.6 30 C 37.4 26.4, 40.6 25.6, 41.8 27.6 C 41.4 30, 38.4 31.6, 35.6 31.2 Z", leafB, bodyOut) }
    else path("M36.6 32.4 C 39.6 31.2, 41 33.2, 39.4 35.2 C 37.6 36, 35.4 35, 34.6 33.4 Z", leafB, bodyOut)
}

private fun Pen.wren(p: ArtPose) {
    val deep = mix(ACCENT, BG, .28); val mid = mix(ACCENT, mix(BG, MUTED, .55), .12); val lit = mix(mix(ACCENT, TEXT, .28), ACCENT, .42)
    val body = mix(mix(ACCENT, WARNING, .5), TEXT, .22); val bodyDk = mix(body, BG, .28); val outline = mix(BORDER, ACCENT, .4)
    val belly = mix(TEXT, WARNING, .1); val scallop = alpha(mix(belly, WARNING, .5), 70); val wing = mix(body, BG, .2); val bar = alpha(mix(BG, body, .4), 55)
    val beak = mix(WARNING, DANGER, .22); val dark = mix(BG, MUTED, .08); val bark = mix(mix(WARNING, DANGER, .3), BG, .55); val berry = mix(DANGER, WARNING, .1)
    val pa = p == ArtPose.Paused; val d = if (pa) 1.5 else 0.0
    ell(23, 49, 17, 1.6, alpha(BLACK, 22))
    g(rot(if (pa) 18 else 0, 36, 34)) {
        path("M34 31 C 38 24, 42 15.4, 46.6 11.6 C 48.8 14.6, 47 22.4, 41 33 Z", bodyDk, outline)
        path("M41.6 22.4 L 46 23.6 M43.4 18 L 47.2 19 M39.8 26.6 L 44.2 28", null, bar, .9)
    }
    path("M22.5 ${10 + d} C 18.5 ${6 + d}, 19.5 ${1 + d}, 23.5 ${2.5 + d} C 25.2 ${5 + d}, 24.8 ${7.8 + d}, 22.5 ${10 + d} Z", mix(body, ACCENT, .4))
    path("M24 ${10 + d} C 26 ${5 + d}, 30.5 ${4 + d}, 31 ${6.8 + d} C 29.5 ${9.2 + d}, 26.8 ${10.4 + d}, 24 ${10 + d} Z", mix(body, ACCENT, .25))
    path("M1 45.6 Q 14 43.6 23 45 Q 34 46.6 45 44.2", null, bark, 2.4); path("M37 45.4 Q 40 48 42.6 48.2", null, bark, 1.2)
    path("M5 45 C 3.6 41.4, 5.4 38.4, 9 38 C 9.4 41.6, 7.6 44.4, 5 45 Z", mid, mix(mid, BG, .35)); path("M5.4 44.6 Q 6.8 41.4 8.6 38.6", null, alpha(deep, 70), .5)
    path("M40.6 44.8 C 43.6 42.6, 46.6 43.4, 47.2 46 C 44.6 47.6, 42 47.2, 40.6 44.8 Z", lit, mix(lit, BG, .35))
    ell(11.4, 47, 1.3, 1.3, berry); ell(13.6, 47.6, 1.1, 1.1, mix(berry, BG, .15)); ell(11, 46.6, .4, .4, alpha(WHITE, 70)); path("M12.4 45.2 L 12.4 46", null, bark, .5)
    ell(23, 28.5, 19, 18, body, outline)
    path("M8 20 C 10 12.6, 16 10.6, 23 10.5", null, alpha(TEXT, 22), 1.8)
    ell(23, 37, 11.5, 8.2, belly)
    for (q in listOf(pt(18, 33.4), pt(23, 32.6), pt(28, 33.4), pt(15.6, 37.6), pt(20.4, 37), pt(25.6, 37), pt(30.4, 37.6), pt(18, 41.2), pt(23, 41), pt(28, 41.2)))
        path("M${q.x - 1.4} ${q.y} Q ${q.x} ${q.y + 1.3} ${q.x + 1.4} ${q.y}", null, scallop, .6)
    g(origin = o(8, 28), part = ArtPart.FlapL) {
        path("M8 27 Q 0.5 33 4.5 41 Q 10.5 39.5 10.8 32 Q 10.5 28 8 27 Z", wing, outline)
        path("M4.4 33.6 L 9.4 33 M3.8 36.6 L 9.6 36 M5 39.4 L 9.6 38.6", null, bar, .7)
    }
    g(origin = o(38, 28), part = ArtPart.FlapR) {
        path("M38 27 Q 45.5 33 41.5 41 Q 35.5 39.5 35.2 32 Q 35.5 28 38 27 Z", wing, outline)
        path("M41.6 33.6 L 36.6 33 M42.2 36.6 L 36.4 36 M41 39.4 L 36.4 38.6", null, bar, .7)
    }
    for (x in listOf(18.4, 27.6)) path("M${x - 1.6} 46.8 Q ${x - 1.4} 44.4 $x 44.6 Q ${x + 1.4} 44.4 ${x + 1.6} 46.8 M$x 44.6 L $x 47", null, beak, 1)
    path("M10.8 ${19.6 + d * .4} Q 15.6 ${16.8 + d * .4} 20.2 ${19.4 + d * .4}", null, alpha(belly, 80), 1.2)
    path("M25.8 ${19.4 + d * .4} Q 30.4 ${16.8 + d * .4} 35.2 ${19.6 + d * .4}", null, alpha(belly, 80), 1.2)
    cuteEye(15.8, 25 + d * .4, 4, 4.6, dark, p); cuteEye(30.2, 25 + d * .4, 4, 4.6, dark, p)
    ell(10.8, 31.5, 3, 1.7, alpha(DANGER, 42)); ell(35.2, 31.5, 3, 1.7, alpha(DANGER, 42))
    path("M20.4 29.3 Q 23 28.1 25.6 29.3 Q 24 32.8 23 32.8 Q 22 32.8 20.4 29.3 Z", beak, mix(BG, WARNING, .5)); ell(22, 29.4, .8, .35, alpha(WHITE, 45))
}

private fun starPts(n: Int, r1: Double, r2: Double, cx: Double, cy: Double, rot: Double) = List(n * 2) { i ->
    val a = rot + PI * i / n; val r = if (i % 2 == 1) r2 else r1; pt(r2(cx + cos(a) * r), r2(cy + sin(a) * r))
}
private fun ngon(n: Int, r: Double, cx: Double, cy: Double, rot: Double) = List(n) { i ->
    val a = rot + PI * 2 * i / n; pt(r2(cx + cos(a) * r), r2(cy + sin(a) * r))
}

/** `CUBBY_SHAPES[shape].g(fill)`; [gloss] is `gl`, [faceY] is `fy`. */
private class ShapeSpec(val gloss: Pt?, val faceY: Double, val draw: Pen.(Color) -> Unit)

private val SHAPES: Map<AvatarShape, ShapeSpec> = mapOf(
    AvatarShape.Circle to ShapeSpec(pt(15.6, 13.6), 0.0) { f -> ell(23, 24, 17, 17, f) },
    AvatarShape.Blob to ShapeSpec(null, 0.0) { f -> path("M12 13 C 16 5.6, 28.6 5.4, 32.4 10.6 C 40.4 9.6, 43.6 19.6, 38.6 25 C 42.4 32.4, 36.4 41.6, 28.4 38.4 C 24.4 44.6, 12.4 42.6, 11.2 35.4 C 4 33.4, 3.6 22.4, 9.8 19.8 C 8 16.6, 9.2 14.4, 12 13 Z", f) },
    AvatarShape.Square to ShapeSpec(null, 0.0) { f -> g(rot(-9, 23, 24)) { rp(listOf(pt(10, 11), pt(36, 11), pt(36, 37), pt(10, 37)), f, 7) } },
    AvatarShape.Sparkle to ShapeSpec(pt(20, 17.6), 0.0) { f -> path("M23 5 Q 26.4 20.6 42 24 Q 26.4 27.4 23 43 Q 19.6 27.4 4 24 Q 19.6 20.6 23 5 Z", f, f, 5) },
    AvatarShape.Clover to ShapeSpec(null, 0.0) { f ->
        listOf(pt(16.4, 17.4), pt(29.6, 17.4), pt(16.4, 30.6), pt(29.6, 30.6)).forEach { ell(it.x, it.y, 8.6, 8.6, f) }; ell(23, 24, 9, 9, f)
    },
    AvatarShape.Heart to ShapeSpec(pt(14, 15), -1.4) { f -> path("M23 41.6 C 10 33.6, 4.6 25.6, 5.6 17.4 C 6.6 10, 15.4 6.8, 23 13.8 C 30.6 6.8, 39.4 10, 40.4 17.4 C 41.4 25.6, 36 33.6, 23 41.6 Z", f) },
    AvatarShape.Flower to ShapeSpec(null, 0.0) { f -> ngon(6, 10.4, 23.0, 24.0, -PI / 2).forEach { ell(it.x, it.y, 8, 8, f) }; ell(23, 24, 11, 11, f) },
    AvatarShape.Drop to ShapeSpec(pt(18.4, 18.6), 3.0) { f -> path("M23 5.6 C 30.4 14.6, 39.6 22, 39.6 30.4 C 39.6 38.4, 32.4 43.4, 23 43.4 C 13.6 43.4, 6.4 38.4, 6.4 30.4 C 6.4 22, 15.6 14.6, 23 5.6 Z", f) },
    AvatarShape.Pill to ShapeSpec(pt(13, 18.4), 0.0) { f -> box(4.6, 13.4, 36.8, 22.6, 11.3, f) },
    AvatarShape.Triangle to ShapeSpec(pt(19.4, 21), 5.0) { f -> rp(listOf(pt(23, 9), pt(39.6, 38.4), pt(6.4, 38.4)), f, 8) },
    AvatarShape.House to ShapeSpec(pt(16, 16), 1.6) { f -> rp(listOf(pt(23, 8), pt(39.4, 19.6), pt(34.2, 38.6), pt(11.8, 38.6), pt(6.6, 19.6)), f, 7) },
    AvatarShape.Cog to ShapeSpec(pt(16, 14.6), 0.0) { f -> rp(starPts(8, 18.4, 13.4, 23.0, 24.0, -PI / 2), f, 4) },
    AvatarShape.Hexagon to ShapeSpec(pt(15.6, 14), 0.0) { f -> rp(ngon(6, 16.6, 23.0, 24.0, 0.0), f, 7) },
)

private fun Pen.cubbyShape(p: ArtPose, spec: ShapeSpec) {
    val pa = p == ArtPose.Paused; val ap = p == ArtPose.Approval; val fy = spec.faceY
    val body = mix(ACCENT, TEXT, .08); val rim = mix(ACCENT, BG, .42); val feet = mix(ACCENT, BG, .3); val dark = mix(BG, MUTED, .06)
    ell(23, 48.4, 14, 2, alpha(BLACK, 28))
    g(rot(if (ap) 5 else 0, 23, 44)) { g(part = ArtPart.CubbyHover) {
        g(tr(0, if (pa) 1.6 else 0), sc(1, if (pa) .94 else 1), origin = o(23, 44)) {
            ell(17, 45.2, 3.2, 2, feet); ell(29, 45.2, 3.2, 2, feet)
            g(tr(0, 1.8)) { spec.draw(this, rim) }
            spec.draw(this, body)
            val gl = spec.gloss ?: pt(15, 13)
            g(rot(-28, gl.x, gl.y)) { ell(gl.x, gl.y, 4, 1.6, alpha(WHITE, 34)) }
            ell(gl.x + 5, gl.y - 1.6, .8, .8, alpha(WHITE, 45))
            val ey = 22.6 + fy
            cuteEye(18.4, ey, 3.1, 3.6, dark, p, if (ap) .8 else 0); cuteEye(27.6, ey, 3.1, 3.6, dark, p, if (ap) .8 else 0)
            ell(13.6, ey + 5.4, 2.2, 1.2, alpha(DANGER, 40)); ell(32.4, ey + 5.4, 2.2, 1.2, alpha(DANGER, 40))
            if (pa) path("M21.2 ${ey + 7} Q 23 ${ey + 5.9} 24.8 ${ey + 7}", null, dark, 1.1)
            else path("M20.8 ${ey + 5.4} Q 23 ${ey + 8.2} 25.2 ${ey + 5.4} Q 23 ${ey + 6.3} 20.8 ${ey + 5.4} Z", dark, dark, .8)
        }
    } }
}

private fun Pen.cubby(p: ArtPose, shape: AvatarShape) {
    SHAPES[shape]?.let { return cubbyShape(p, it) }
    val pa = p == ArtPose.Paused; val ap = p == ArtPose.Approval
    val sq = if (pa) 1.6 else 0.0
    val T = pt(23, 5.4 + sq * 1.6); val UR = pt(39.6, 14.8 + sq); val LR = pt(39.6, 34); val B = pt(23, 43.4); val LL = pt(6.4, 34); val UL = pt(6.4, 14.8 + sq); val C = pt(23, 24.2 + sq)
    val top = mix(ACCENT, TEXT, .38); val left = mix(ACCENT, TEXT, .06); val right = mix(ACCENT, BG, .32)
    val edge = mix(ACCENT, BG, .55); val groove = mix(ACCENT, BG, .5); val glowc = mix(ACCENT, TEXT, .62); val dark = mix(BG, MUTED, .06)
    ell(23, 48.4, 15, 2, alpha(BLACK, 28))
    g(rot(if (ap) 5 else 0, 23, 44)) { g(part = ArtPart.CubbyHover) {
        ell(16.6, 45.6, 3.2, 2, mix(right, BG, .15), edge); ell(29.4, 45.6, 3.2, 2, mix(right, BG, .15), edge)
        ell(4.4, 30.6, 2.4, 3.4, left, edge)
        if (ap) g(origin = o(40, 26), part = ArtPart.CubbyWave) { ell(43.2, 20.4, 2.4, 3.4, right, edge) } else ell(41.6, 30.6, 2.4, 3.4, right, edge)
        rp(listOf(T, UR, LR, B, LL, UL), edge, 5)
        rp(listOf(T, UR, C, UL), top, 3.2); rp(listOf(UL, C, B, LL), left, 3.2); rp(listOf(UR, LR, B, C), right, 3.2)
        path("M${UL.x + 1} ${UL.y + .4} L ${C.x} ${C.y - .4} L ${UR.x - 1} ${UR.y + .4}", null, alpha(WHITE, 34), 1)
        path("M${C.x} ${C.y + .6} L ${B.x} ${B.y - 1.4}", null, alpha(WHITE, 18), .8)
        g(rot(-30, 16, 10.6)) { ell(16, 10.6 + sq, 4.6, 1.5, alpha(WHITE, 34)) }
        ell(23.6, 8.4 + sq, 1, .6, alpha(WHITE, 45))
        path("M8.6 18.4 L 8.6 28", null, alpha(WHITE, 22), 1.4)
        val eL = pt(16.4, 24 + sq); val eR = pt(29.6, 24 + sq); val m = pt(23, 37.4)
        val dL = pt(UL.x + 4.6, UL.y + 2.66); val dR = pt(UR.x - 4.6, UR.y + 2.66)
        val trc = "M${UL.x + 1.2} ${UL.y + .7} L ${dL.x} ${dL.y} M${UR.x - 1.2} ${UR.y + .7} L ${dR.x} ${dR.y} M${B.x} ${B.y - 1.6} L ${m.x} ${m.y + 1.2}"
        path(trc, null, groove, 2); path(trc, null, alpha(glowc, if (pa) 20 else 55), .8)
        if (!pa) path(trc, null, TEXT, .9, flow = true)
        for (q in listOf(dL, dR, m)) { ell(q.x, q.y, 1.5, 1.5, groove); ell(q.x, q.y, .8, .8, if (pa) alpha(glowc, 30) else glowc) }
        for (q in listOf(eL, eR)) ell(q.x, q.y + .3, 4.2, 4.7, alpha(edge, 45))
        cuteEye(eL.x, eL.y, 3.4, 3.9, dark, p, if (ap) .8 else 0); cuteEye(eR.x, eR.y, 3.4, 3.9, dark, p, if (ap) .8 else 0)
        ell(11.6, 29.6 + sq * .5, 2.4, 1.3, alpha(DANGER, 42)); ell(34.4, 29.6 + sq * .5, 2.4, 1.3, alpha(DANGER, 42))
        if (pa) path("M21 ${31.6 + sq * .4} Q 23 ${30.4 + sq * .4} 25 ${31.6 + sq * .4}", null, dark, 1.1)
        else path("M20.4 29.8 Q 23 33.2 25.6 29.8 Q 23 30.8 20.4 29.8 Z", dark, dark, .8)
    } }
}

private fun Pen.moss(p: ArtPose) {
    val tone = mix(ACCENT, WARNING, .3); val body = mix(MUTED, tone, .16); val outline = mix(BORDER, tone, .22); val panel = mix(BG, MUTED, .55)
    val deep = mix(ACCENT, BG, .28); val mid = mix(ACCENT, panel, .12); val lit = mix(mix(ACCENT, TEXT, .28), ACCENT, .42)
    val seam = mix(body, BG, .45); val hi = alpha(WHITE, 9); val rivet = mix(body, TEXT, .22); val metalDk = mix(body, BG, .22)
    val pa = p == ArtPose.Paused; val ap = p == ArtPose.Approval; val d = if (pa) 1.2 else 0.0; val gaze = if (ap) 1.1 else 0.0
    val tilt = if (ap) 4 else if (pa) -3 else 0
    val glow = mix(WARNING, TEXT, .35); val core = mix(WARNING, TEXT, .72)
    ell(23, 48.4, 22, 2.2, alpha(BLACK, 24))
    path("M4 28 Q 4 22.6 10 22.2 L 36 22.2 Q 42 22.6 42 28 L 40 43 Q 39.4 47 35 47 L 11 47 Q 6.6 47 6 43 Z", body, outline)
    path("M9 25 Q 23 23.6 37 25", null, hi, 1.4)
    path("M11 38 Q 23 39.6 35 38", null, seam, .8); ell(23, 32, 3.2, 3.2, metalDk, outline); ell(23, 32, 1.5, 1.5, alpha(WARNING, 55))
    for (x in listOf(14, 32)) ell(x, 40.8, 1, 1, rivet)
    puffs(listOf(c3(33.4, 42.4, 1.9), c3(35.8, 41.4, 1.5)), deep, mix(deep, BG, .3))
    for ((sx, dir) in listOf(3.6 to -1, 42.4 to 1)) {
        box(sx - 4.2, 28, 8.4, 13, 3.6, metalDk, outline)
        path("M${sx - 3.4} 34.5 L ${sx + 3.4} 34.5", null, seam, .8)
        ell(sx, 43.2, 5, 4.2, body, outline); path("M${sx - 1.4} 41.8 L ${sx - 1.4} 45.2 M${sx + 1.4} 41.8 L ${sx + 1.4} 45.2", null, seam, .7)
        ell(sx + dir * .4, 26.2, 6.2, 5, body, outline); path("M${sx - 4} 24.2 Q $sx 22 ${sx + 4} 24.2", null, hi, 1.2)
        for (a in listOf(-2.8, 0.0, 2.8)) ell(sx + a, 29.6, .7, .7, rivet)
    }
    puffs(listOf(c3(3, 22.6, 3.4), c3(7.6, 22.4, 3.2), c3(12.4, 23, 3.4), c3(33.6, 23, 3.4), c3(38.4, 22.4, 3.2), c3(43, 22.6, 3.4), c3(17, 24, 2.6), c3(29, 24, 2.6)), mid, mix(mid, BG, .35))
    ell(6, 21.4, 2.2, 1.3, lit); ell(39.6, 21.4, 2.4, 1.3, lit); ell(12.6, 22.6, 1.6, 1, deep); ell(34, 23.2, 1.8, 1.1, deep)
    for (q in listOf(c3(1.4, 25, 3.4), c3(9.6, 25.4, 4.6), c3(14.6, 26, 2.6), c3(36.6, 25.4, 3), c3(44.2, 25, 4.2), c3(30.4, 26, 3.4))) {
        val x = q.x; val y = q.y; val l = q.r
        path("M${x - 1} $y L ${x - .6} ${y + l - 1} Q $x ${y + l + .6} ${x + .6} ${y + l - 1} L ${x + 1} $y Z", mid)
    }
    path("M6.6 20 Q 6.2 16.6 7 14.6", null, deep, 1.1); path("M7 15.6 C 4.6 15.8, 2.6 14.4, 2.4 12.4 C 4.8 12, 6.6 13.4, 7 15.6 Z", lit); path("M7 15.2 C 8.6 14.2, 10.6 13.6, 11.6 14.6 C 10.4 16.4, 8.4 16.4, 7 15.2 Z", mid)
    for (i in 0 until 6) { val a = i * PI / 3; ell(r2(39.4 + cos(a) * 1.7), r2(18.6 + sin(a) * 1.7), 1.1, 1.1, mix(TEXT, WARNING, .1)) }
    ell(39.4, 18.6, 1.1, 1.1, WARNING); path("M39.4 20.2 L 39.6 21.6", null, deep, .8)
    g(rot(tilt, 23, 22)) { g(tr(0, d)) {
        box(19, 19, 8, 5, 2, metalDk)
        ell(12.6, 12.6, 2.3, 2.6, metalDk, outline); ell(33.4, 12.6, 2.3, 2.6, metalDk, outline); ell(12.4, 12.6, .8, .8, rivet); ell(33.6, 12.6, .8, .8, rivet)
        path("M13.6 11.6 C 13.6 -2.2, 32.4 -2.2, 32.4 11.6 L 33.4 18.4 Q 33.6 22.6, 29.6 22.8 L 16.4 22.8 Q 12.4 22.6 12.6 18.4 Z", body, outline)
        path("M27 2.4 Q 29.6 4 30.6 7", null, hi, 1.6)
        puffs(listOf(c3(15.4, 4.6, 2.4), c3(18.4, 2.2, 2.8), c3(22.2, 1.2, 2.6), c3(25.4, 1.6, 1.8)), mid, mix(mid, BG, .35))
        ell(17.6, 1.4, 1.6, .9, lit); ell(22, .2, 1.4, .8, lit); ell(15, 5.4, 1.1, .8, deep)
        path("M14.6 6.2 L 14.9 8.6 Q 15.3 9.4 15.7 8.6 L 16 6.2 Z", mid); path("M19.6 4.4 L 19.8 6 Q 20.2 6.6 20.6 6 L 20.8 4.4 Z", mid)
        box(28.3, 1.2, 1.4, 2.8, .6, mix(TEXT, WARNING, .12)); path("M26.6 1.9 Q 29 -1.9 31.4 1.9 Z", mix(DANGER, WARNING, .35))
        ell(28.2, .5, .45, .45, alpha(WHITE, 70)); ell(29.9, 1, .35, .35, alpha(WHITE, 70))
        box(14.2, 8.4, 17.6, 2.6, 1.3, metalDk); path("M15.4 8.8 L 30.6 8.8", null, hi, .6)
        for (x in listOf(18.6, 27.4)) {
            ell(x, 13, 3.4, 3.2, mix(BG, body, .35), outline)
            if (pa) path("M${x - 2.2} 13.4 Q $x 14.6 ${x + 2.2} 13.4", null, mix(BG, WARNING, .45), 1.1)
            else {
                g(part = ArtPart.MossGlow) { ell(x, 13, 4.6, 4.4, alpha(WARNING, 14)); ell(x + gaze, 13, 2.4, 2.3, glow); ell(x + gaze, 13, 1.3, 1.2, core) }
                ell(x - 1 + gaze, 12, .7, .6, alpha(WHITE, 75))
            }
        }
        path("M13.4 17.4 Q 23 18.8 32.6 17.4", null, seam, .8)
        for (x in listOf(19.4, 22.3, 25.2)) box(x, 19.2, 1.4, 2, .6, seam)
    } }
}

private fun Pen.pup(p: ArtPose) {
    val cream = mix(TEXT, WARNING, .07); val apricot = mix(mix(WARNING, TEXT, .52), MUTED, .12); val earc = mix(cream, apricot, .78)
    val outline = mix(MUTED, WARNING, .18); val dark = mix(BG, MUTED, .06); val d = if (p == ArtPose.Paused) 1.0 else 0.0
    ell(23, 47.6, 14, 2, alpha(BLACK, 24))
    g(origin = o(33, 40), part = ArtPart.Wag) {
        puffs(listOf(c3(35, 39, 3.8), c3(39.6, 36, 4.2), c3(42.6, 31.4, 4), c3(42.4, 26.2, 3.5), c3(39.8, 23.2, 2.8)), apricot, outline)
        ell(43, 30, 1.5, 3.4, alpha(WHITE, 24))
    }
    puffs(listOf(c3(23, 40.5, 9), c3(13.5, 39.5, 4), c3(16.5, 35.5, 4), c3(23, 34.5, 4.5), c3(29.5, 35.5, 4), c3(32.5, 39.5, 4), c3(15, 43.6, 3.6), c3(31, 43.6, 3.6), c3(23, 44.5, 4)), apricot, outline)
    ell(23, 41.5, 7.5, 6.8, cream); ell(17.5, 45.2, 4, 3, cream); ell(28.5, 45.2, 4, 3, cream)
    ell(17.5, 47.2, 3.4, 1.8, mix(cream, MUTED, .25)); ell(28.5, 47.2, 3.4, 1.8, mix(cream, MUTED, .25))
    box(15, 36.4, 16, 2.6, 1.3, ACCENT); ell(23, 40.2, 1.8, 1.8, WARNING, mix(BG, WARNING, .5))
    val earL = listOf(c3(9.6, 11.5 + d, 4.4), c3(6.6, 15.5 + d, 4.2), c3(7.4, 20.2 + d, 3.4))
    puffs(earL + earL.map { c3(46 - it.x, it.y, it.r) }, earc, outline)
    ell(6, 15.8 + d, 2, 2.6, alpha(apricot, 70)); ell(40, 15.8 + d, 2, 2.6, alpha(apricot, 70))
    puffs(listOf(c3(23, 20, 12.6), c3(16, 10.6, 5.2), c3(23, 8.6, 5.6), c3(30, 10.6, 5.2), c3(12.2, 17, 5), c3(33.8, 17, 5), c3(13.6, 25, 5), c3(32.4, 25, 5), c3(17.2, 29.2, 5), c3(28.8, 29.2, 5), c3(23, 30, 6)), cream, outline)
    ell(18.5, 8.6, 2.6, 1.3, alpha(WHITE, 35)); ell(25.5, 6.8, 2.2, 1.1, alpha(WHITE, 30))
    ell(16.4, 21.4, 3.8, 3.4, alpha(apricot, 38)); ell(29.6, 21.4, 3.8, 3.4, alpha(apricot, 38))
    ell(20.2, 29.2, 3.6, 2.6, alpha(apricot, 30)); ell(25.8, 29.2, 3.6, 2.6, alpha(apricot, 30))
    cuteEye(16.4, 20.6, 2.6, 2.9, dark, p, .8); cuteEye(29.6, 20.6, 2.6, 2.9, dark, p, .8)
    ell(11.8, 25.6, 2.2, 1.3, alpha(DANGER, 30)); ell(34.2, 25.6, 2.2, 1.3, alpha(DANGER, 30))
    ell(23, 26.2, 3.3, 2.6, dark); ell(22, 25.4, 1, .6, alpha(TEXT, 75))
    path("M21.2 29.6 Q 23 31 24.8 29.6", null, mix(dark, apricot, .35), .9)
}

private fun Pen.cap(p: ArtPose) {
    val red = mix(mix(DANGER, WARNING, .28), MUTED, .12); val redDk = mix(red, BG, .3); val redHi = mix(red, TEXT, .35)
    val spot = mix(TEXT, WARNING, .08); val spotSh = alpha(mix(BG, DANGER, .5), 35); val stem = mix(TEXT, WARNING, .14); val stemSh = mix(stem, MUTED, .3)
    val gill = mix(stem, WARNING, .2); val outline = mix(BORDER, DANGER, .3); val dark = mix(BG, MUTED, .08)
    val mid = mix(ACCENT, mix(BG, MUTED, .55), .12); val lit = mix(mix(ACCENT, TEXT, .28), ACCENT, .42)
    val pa = p == ArtPose.Paused; val ap = p == ArtPose.Approval; val d = if (pa) 2 else 0; val tilt = if (ap) 6 else if (pa) -2 else 0
    ell(23, 48.4, 19, 2, alpha(BLACK, 24))
    path("M3.4 46 Q 2.6 39.4 5.2 36.4 Q 4.6 40.6 6 46 Z", lit); path("M5.6 46 Q 6.4 41.4 9.2 39.6 Q 7.6 43 8 46 Z", mid)
    box(39.2, 41, 2.6, 5, 1.2, stem, outline); path("M36.6 41.6 C 36.6 37.4, 44.4 37.4, 44.4 41.6 Z", red, outline); ell(39.2, 39.6, .8, .6, spot); ell(41.8, 40.4, .6, .5, spot)
    puffs(listOf(c3(8, 46, 2.6), c3(12.6, 46.6, 2.8), c3(18, 47, 2.4), c3(28, 47, 2.4), c3(33.6, 46.6, 2.8), c3(38.4, 46.4, 2.2)), mid, mix(mid, BG, .35))
    ell(12, 45.2, 1.6, .9, lit); ell(33.4, 45.2, 1.6, .9, lit)
    g(part = ArtPart.CapBob) {
        path("M14 25 C 11.4 33, 11 41, 14.6 45.6 Q 16 46.8 18.4 46.8 L 27.6 46.8 Q 30 46.8 31.4 45.6 C 35 41, 34.6 33, 32 25 Z", stem, outline)
        path("M29.6 28 C 31.6 34, 31.8 40, 29.4 45", null, alpha(stemSh, 70), 2.2)
        path("M12.4 36 Q 8.6 37 9 40.4 Q 11.6 41 12.6 39", stem, outline); path("M33.6 36 Q 37.4 37 37 40.4 Q 34.4 41 33.4 39", stem, outline)
        cuteEye(18.6, 34.6, 2.8, 3.3, dark, p); cuteEye(27.4, 34.6, 2.8, 3.3, dark, p)
        ell(15, 39, 2.2, 1.3, alpha(DANGER, 40)); ell(31, 39, 2.2, 1.3, alpha(DANGER, 40))
        if (pa) path("M21.2 41.2 Q 23 40 24.8 41.2", null, dark, 1.1) else path("M20.8 39.6 Q 23 42 25.2 39.6", null, dark, 1.2)
        g(tr(0, d), rot(tilt, 23, 22)) {
            path("M13.2 26 Q 15 30.4 17 28.4 Q 19 31 21 28.6 Q 23 31.2 25 28.6 Q 27 31 29 28.4 Q 31 30.4 32.8 26 Z", mix(stem, TEXT, .2), outline)
            ell(23, 24.6, 18.4, 3.2, gill, outline)
            var x = 8
            while (x <= 38) { path("M$x 23.8 L ${23 + (x - 23) * .55} 26.2", null, alpha(mix(gill, BG, .4), 70), .6); x += 3 }
            path("M2.6 23.6 C 1.6 9.6, 12 2.6, 23 2.6 C 34 2.6, 44.4 9.6, 43.4 23.6 Q 43 25.2, 40.4 24.4 Q 23 21.2, 5.6 24.4 Q 3 25.2, 2.6 23.6 Z", red, outline)
            path("M5 22.6 Q 23 19.4 41 22.6", null, alpha(redDk, 80), 2)
            path("M8.6 12.4 Q 12.6 6.6 19.4 5.4", null, alpha(redHi, 75), 2.2); ell(11, 9.4, 1, .8, alpha(WHITE, 55))
            for (s in listOf(listOf(15.2, 9.6, 3.2, 2.4), listOf(26.6, 6.6, 2.6, 1.9), listOf(34.8, 12.4, 3.4, 2.6), listOf(8.4, 17.4, 2.2, 1.9),
                    listOf(22.0, 15.2, 2.4, 2.0), listOf(38.8, 19.6, 1.6, 1.3), listOf(29.0, 19.4, 1.5, 1.2), listOf(14.6, 20.6, 1.4, 1.1))) {
                val (sx, sy, rx, ry) = s
                ell(sx + .3, sy + .5, rx, ry, spotSh); ell(sx, sy, rx, ry, spot); ell(sx - rx * .3, sy - ry * .35, rx * .35, ry * .3, alpha(WHITE, 60))
            }
        }
    }
}

private fun Pen.bloom(p: ArtPose) {
    val petal = mix(TEXT, WARNING, .04); val petalB = mix(petal, MUTED, .22); val tip = alpha(mix(DANGER, TEXT, .55), 28); val pOut = alpha(mix(BORDER, MUTED, .4), 70)
    val gold = mix(WARNING, TEXT, .12); val goldDk = mix(WARNING, DANGER, .25); val dark = mix(BG, MUTED, .08)
    val deep = mix(ACCENT, BG, .28); val mid = mix(ACCENT, mix(BG, MUTED, .55), .12); val lit = mix(mix(ACCENT, TEXT, .28), ACCENT, .42); val stemc = mix(ACCENT, BG, .22)
    val clay = mix(mix(DANGER, WARNING, .55), MUTED, .3); val clayDk = mix(clay, BG, .3); val outline = mix(BORDER, WARNING, .3)
    val pa = p == ArtPose.Paused; val ap = p == ArtPose.Approval; val cx = 23.0; val cy = 16 + (if (pa) 1.5 else 0.0); val tilt = if (ap) 8 else if (pa) -6 else 0
    ell(23, 48.4, 13, 2, alpha(BLACK, 24))
    path("M23 ${cy + 8} Q 21 32 23 41", null, stemc, 2.2)
    path("M22.2 34 C 17 30.4, 11.6 31.4, 9.4 34.2 C 13 37, 18.6 37, 22.2 34 Z", lit, mix(lit, BG, .35)); path("M21.6 34 Q 16 33.4 11 34.2", null, alpha(deep, 70), .7)
    if (ap) path("M23.6 31.6 C 26.4 26, 32.4 23.4, 36 24.8 C 35 29, 29.6 32.4, 23.6 31.6 Z", mid, mix(mid, BG, .35))
    else path("M23.6 32 C 28.6 28.4, 34 29.6, 36.2 32.4 C 32.6 35.2, 27 35, 23.6 32 Z", mid, mix(mid, BG, .35))
    path("M13.4 42.4 L 32.6 42.4 L 30.6 48 Q 30.2 48.8 29.2 48.8 L 16.8 48.8 Q 15.8 48.8 15.4 48 Z", clay, outline)
    path("M17 44.6 L 29 44.6", null, alpha(clayDk, 60), .8)
    box(12, 39.6, 22, 4, 1.6, mix(clay, TEXT, .12), outline)
    puffs(listOf(c3(14.6, 39.6, 1.8), c3(18, 39, 2), c3(21.8, 39.4, 1.6), c3(26, 39, 2), c3(29.6, 39.4, 1.8), c3(32, 40, 1.3)), mid, mix(mid, BG, .35)); ell(18, 38.4, 1.1, .6, lit); ell(26, 38.4, 1.1, .6, lit)
    path("M15.6 41.2 L 15.8 42.8 Q 16.1 43.4 16.4 42.8 L 16.6 41.2 Z", mid); path("M28 41 L 28.2 43.2 Q 28.5 43.8 28.8 43.2 L 29 41 Z", mid)
    g(rot(tilt, cx, cy + 8)) {
        g(origin = o(cx, cy), part = ArtPart.BloomPetals) {
            val n = 13; val l = if (pa) 7.6 else 8.6
            for ((off, col, len) in listOf(Triple(PI / n, petalB, l - .6), Triple(0.0, petal, l))) {
                for (i in 0 until n) {
                    val a = off + (2 * PI / n) * i; val droop = if (pa) max(0.0, sin(a)) * 2.4 else 0.0
                    val px = r2(cx + cos(a) * (len + 2.6)); val py = r2(cy + sin(a) * (len + 2.6) + droop); val deg = Math.round(((a * 180 / PI) + 90) * 10) / 10.0
                    g(rot(deg, px, py)) { ell(px, py, 2.5, len * .72, col, pOut); ell(px, py - len * .5, 1.5, 1.4, tip) }
                }
            }
        }
        ell(cx, cy + 1.2, 9.4, 9, alpha(BLACK, 18)); ell(cx, cy, 9.4, 9, goldDk, outline); ell(cx, cy - .4, 8.4, 8, gold)
        for (i in 0 until 16) { val a = (2 * PI / 16) * i; ell(r2(cx + cos(a) * 7.2), r2(cy + sin(a) * 6.8), .55, .55, alpha(goldDk, 55)) }
        ell(cx - 3.6, cy - 4.4, 2.4, 1.2, alpha(WHITE, 45))
        cuteEye(cx - 3.4, cy - .4, 2.2, 2.6, dark, p); cuteEye(cx + 3.4, cy - .4, 2.2, 2.6, dark, p)
        ell(cx - 6, cy + 2.8, 1.7, 1, alpha(DANGER, 45)); ell(cx + 6, cy + 2.8, 1.7, 1, alpha(DANGER, 45))
        if (pa) path("M${cx - 1.6} ${cy + 4.4} Q $cx ${cy + 3.4} ${cx + 1.6} ${cy + 4.4}", null, dark, 1)
        else path("M${cx - 1.8} ${cy + 3.2} Q $cx ${cy + 5.2} ${cx + 1.8} ${cy + 3.2}", null, dark, 1.1)
    }
}

private fun Pen.bolt(p: ArtPose) {
    val body = mix(mix(WARNING, DANGER, .12), MUTED, .38); val bodyDark = mix(body, BG, .3); val outline = mix(BORDER, WARNING, .2)
    val metal = mix(MUTED, TEXT, .32); val steel = mix(MUTED, TEXT, .5); val dark = mix(MUTED, BG, .35); val lens = mix(BG, MUTED, .05)
    val ap = p == ArtPose.Approval; val pa = p == ArtPose.Paused; val dy = if (pa) 2.5 else 0.0
    ell(23, 48.3, 19, 2, alpha(BLACK, 24))
    for (x0 in listOf(3, 25)) {
        box(x0, 38, 18, 9.5, 4.75, dark, outline); box(x0 + 2, 39.3, 14, 1.4, .7, alpha(TEXT, 10))
        for (k in 0..2) { ell(x0 + 4.5 + k * 4.5, 43.2, 2.1, 2.1, metal); ell(x0 + 4.5 + k * 4.5, 43.2, .8, .8, dark) }
    }
    box(3.5, 29, 6, 3.6, 1.8, metal, outline); ell(4, 30.8, 2.4, 2.4, dark)
    g(origin = o(4, 31), part = ArtPart.ToolL) {
        box(2.6, 19, 2.8, 12.5, 1.4, steel, outline); box(3.2, 21, 1.6, 8, .8, alpha(BG, 18))
        ell(4, 17.6, 3.6, 2.8, steel, outline); box(.3, 12.4, 2.6, 5.6, 1.3, steel, outline); box(5.1, 12.4, 2.6, 5.6, 1.3, steel, outline)
        ell(4, 17.6, 1.6, 1.2, steel)
    }
    box(36.5, 29, 6, 3.6, 1.8, metal, outline); ell(42, 30.8, 2.4, 2.4, dark)
    g(origin = o(42, 31), part = ArtPart.ToolR) {
        box(40.3, 21.5, 3.4, 9, 1.7, ACCENT, mix(BG, ACCENT, .4)); box(41, 23, .7, 6, .35, alpha(BG, 30)); box(42.3, 23, .7, 6, .35, alpha(BG, 30))
        box(41.45, 14, 1.1, 8, .5, steel); box(41, 12.8, 2, 1.8, .5, steel)
    }
    box(8, 25.5, 30, 15, 3, SHADOW); box(8, 23.5, 30, 15, 3, body, outline); box(9.5, 24.6, 27, 1.6, .8, alpha(TEXT, 22))
    box(11, 27, 12, 9, 1.6, bodyDark); box(12.5, 28.5, 9, 2.6, 1, mix(BG, ACCENT, .12))
    box(13, 29.1, if (ap) 3 else 6.5, 1.4, .7, if (ap) WARNING else ACCENT)
    box(12.5, 32.6, 2.4, 2.4, 1.2, WARNING); box(16, 32.6, 2.4, 2.4, 1.2, mix(DANGER, BG, .2)); box(19.5, 32.6, 2.4, 2.4, 1.2, metal)
    ell(31, 29.5, 2.6, 2.6, mix(DANGER, BG, .15), bodyDark); box(26.5, 33.5, 9, 1.2, .6, bodyDark); box(26.5, 35.4, 9, 1.2, .6, bodyDark)
    box(21.5, 15.5 + dy, 3, 9 - dy, 1.5, metal, outline); ell(23, 23.6, 3.4, 1.4, dark)
    val tilt = if (ap) 9 else 4
    fun eyeAt(cx: Double, rotDeg: Int, side: Int) {
        val cy = 11 + dy
        g(rot(rotDeg, cx, cy)) {
            box(cx - 7, cy - 6.4, 14, 13, 6.5, metal, outline); box(cx - 5.6, cy - 5.4, 11.2, 1.4, .7, alpha(TEXT, 30))
            ell(cx, cy + .6, 5.2, 5, mix(metal, BG, .35))
            if (pa) {
                ell(cx, cy + .6, 4.5, 4.3, lens); box(cx - 5.4, cy - 4.8, 10.8, 5.8, 2.6, metal)
                path("M${cx - 4} ${cy + 1.6} Q $cx ${cy + 3.4} ${cx + 4} ${cy + 1.6}", null, steel, 1.1)
            } else {
                val gz = if (ap) .9 else 0.0
                ell(cx, cy + .6, 4.5, 4.3, lens); ell(cx + gz, cy + .9, 2.4, 2.3, alpha(ACCENT, 28)); ell(cx + gz, cy + 1, 1.5, 1.4, lens)
                ell(cx - 1.6 + gz, cy - 1.1, 1.7, 1.5, TEXT); ell(cx + 1.9 + gz, cy + 2.6, .7, .6, alpha(TEXT, 80))
            }
            val bi = if (side < 0) 1 else -1
            path("M${cx - 4.6} ${cy - 5.3 + (if (bi > 0) 0 else 1)} L ${cx + 4.6} ${cy - 5.3 + (if (bi > 0) 1 else 0)}", null, mix(metal, BG, .5), 2)
        }
    }
    box(19.5, 10 + dy, 7, 3, 1.5, dark)
    eyeAt(14.2, -tilt, -1); eyeAt(31.8, tilt, 1)
}

private fun Pen.leo(p: ArtPose) {
    val pa = p == ArtPose.Paused; val ap = p == ArtPose.Approval
    val fur = mix(WARNING, TEXT, .38); val furDk = mix(fur, mix(WARNING, DANGER, .45), .42); val cream = mix(TEXT, WARNING, .1)
    val mane = mix(mix(WARNING, DANGER, .45), BG, .22); val maneMid = mix(mix(WARNING, DANGER, .3), BG, .04)
    val outline = mix(mane, BG, .45); val dark = mix(BG, MUTED, .06); val nose = mix(mix(DANGER, WARNING, .2), BG, .38); val pink = alpha(mix(DANGER, TEXT, .45), 65)
    fun e(a: Double, k: Double, cx: Double, cy: Double, rx: Double, ry: Double) = pt(r2(cx + cos(a) * rx * k), r2(cy + sin(a) * ry * k))
    fun locks(n: Int, cx: Double, cy: Double, rx: Double, ry: Double, swirl: Double, w: Double, f: Color, k0: Double, st: Color? = outline) {
        for (i in 0 until n) {
            val a = -PI / 2 + (PI * 2 / n) * i
            val b1 = e(a - w, k0, cx, cy, rx, ry); val b2 = e(a + w, k0, cx, cy, rx, ry); val tip = e(a + swirl, 1.0, cx, cy, rx, ry)
            val c1 = e(a - w * .5 + swirl * .2, .98, cx, cy, rx, ry); val c2 = e(a + w * 1.1, .84, cx, cy, rx, ry)
            path("M${b1.x} ${b1.y} Q ${c1.x} ${c1.y} ${tip.x} ${tip.y} Q ${c2.x} ${c2.y} ${b2.x} ${b2.y} Z", f, st, .7)
        }
    }
    ell(23, 48.4, 17, 2, alpha(BLACK, 28))
    g(origin = o(33, 43), part = ArtPart.Wag) {
        path("M32 44 C 39 46, 43.6 41, 41.6 35.4 C 40.6 32.6, 42 30.4, 44 30.6", null, outline, 3)
        path("M32 44 C 39 46, 43.6 41, 41.6 35.4 C 40.6 32.6, 42 30.4, 44 30.6", null, fur, 1.8)
        locks(7, 44.4, 30.2, 2.6, 2.6, .5, .45, mane, .2); ell(44.4, 30.2, 1.5, 1.5, mane)
    }
    ell(12.6, 42.4, 5.8, 5, fur, outline); ell(33.4, 42.4, 5.8, 5, fur, outline)
    ell(11, 46.2, 3, 1.6, fur, outline); ell(35, 46.2, 3, 1.6, fur, outline)
    path("M14.4 28 C 13 34, 13.2 41, 15.4 46.4 L 30.6 46.4 C 32.8 41, 33 34, 31.6 28 Z", fur, outline)
    path("M18.6 30 C 19 33.4, 20.4 35.6, 23 36.2 C 25.6 35.6, 27 33.4, 27.4 30 Z", cream)
    path("M29.6 31 C 30.8 35, 30.8 40, 29.6 44.6", null, alpha(furDk, 65), 1.6)
    box(16.4, 35.6, 5, 10.8, 2.5, fur, outline); box(24.6, 35.6, 5, 10.8, 2.5, fur, outline)
    path("M17.6 37 L 17.6 44", null, alpha(WHITE, 18), 1); path("M28.4 37 L 28.4 44", null, alpha(furDk, 50), 1)
    ell(18.9, 46.2, 3.5, 2.1, cream, outline); ell(27.1, 46.2, 3.5, 2.1, cream, outline)
    path("M17.8 45.2 L 17.8 47.2 M20 45.2 L 20 47.2 M26 45.2 L 26 47.2 M28.2 45.2 L 28.2 47.2", null, alpha(outline, 70), .5)
    val lift = if (ap) -1.0 else if (pa) 1.6 else 0.0; val tilt = if (ap) -5 else if (pa) 4 else 0
    g(tr(0, lift), rot(tilt, 23, 28)) {
        ell(23, 21.4, 12.6, 13.6, mane)
        locks(18, 23.0, 21.6, 14.6, 15.8, .22, .3, mane, .6)
        locks(15, 23.0, 21.0, 12.0, 13.0, -.2, .34, maneMid, .55, null)
        locks(14, 23.0, 20.6, 10.4, 11.2, .18, .3, mix(maneMid, WARNING, .28), .6, null)
        for (i in 0 until 15) {
            val a = -PI / 2 + (PI * 2 / 15) * i + .1; val q = e(a, .78, 23.0, 21.0, 12.0, 13.0); val r = e(a - .14, .98, 23.0, 21.0, 12.0, 13.0)
            path("M${q.x} ${q.y} L ${r.x} ${r.y}", null, alpha(mane, 60), .6)
        }
        for (s in listOf(listOf(14.6, 26.0, 16.6, 30.6), listOf(31.4, 26.0, 29.4, 30.6), listOf(19.6, 30.4, 21.0, 33.6), listOf(26.4, 30.4, 25.0, 33.6))) {
            val (x1, y1, x2, y2) = s
            path("M$x1 $y1 Q ${(x1 + x2) / 2 + (if (x1 < 23) -1 else 1)} ${(y1 + y2) / 2} $x2 $y2", null, alpha(mane, 80), .7)
        }
        for ((x, dir) in listOf(16.0 to -1, 30.0 to 1)) g(rot(if (pa) dir * 32 else 0, x, 14)) { ell(x, 12.2, 2.4, 2.2, fur, outline); ell(x, 12.5, 1.3, 1.2, pink) }
        path("M23 11.6 C 28.6 11.6, 31.4 15.2, 31.2 19.6 C 31 24.4, 27.4 27.6, 23 27.8 C 18.6 27.6, 15 24.4, 14.8 19.6 C 14.6 15.2, 17.4 11.6, 23 11.6 Z", fur, outline)
        path("M21 11.8 Q 23 14.8 25 11.8 Q 24.4 15.6 23 16.4 Q 21.6 15.6 21 11.8 Z", alpha(furDk, 55))
        ell(18.4, 14.6, 2, .8, alpha(WHITE, 22))
        path("M17.4 16.2 L 20.6 16.8", null, furDk, .9); path("M25.4 16.8 L 28.6 16.2", null, furDk, .9)
        cuteEye(19.6, 19.2, 2.3, 2.7, dark, p, if (ap) -.5 else 0); cuteEye(26.4, 19.2, 2.3, 2.7, dark, p, if (ap) -.5 else 0)
        ell(16.6, 23, 1.9, 1, alpha(DANGER, 34)); ell(29.4, 23, 1.9, 1, alpha(DANGER, 34))
        ell(21.1, 23.8, 2.5, 2, cream); ell(24.9, 23.8, 2.5, 2, cream); ell(23, 25.6, 2.3, 1.5, cream)
        for (q in listOf(pt(20.2, 23.6), pt(21, 24.8), pt(25.8, 23.6), pt(25, 24.8))) ell(q.x, q.y, .26, .26, alpha(outline, 80))
        path("M21 21.4 Q 23 20.6 25 21.4 Q 24.4 23.4 23 23.6 Q 21.6 23.4 21 21.4 Z", nose); ell(22.4, 21.6, .6, .3, alpha(WHITE, 45))
        if (pa) path("M21.6 25.8 Q 23 25.2 24.4 25.8", null, dark, .8)
        else path("M23 23.6 L 23 24.6 M21.4 24.8 Q 22.2 25.8 23 24.6 Q 23.8 25.8 24.6 24.8", null, dark, .75)
    }
}

/** Builds the scene for one look; unknown shapes fall back to the cube (see [AvatarShape.of]). */
internal fun buildCompanionScene(look: AvatarLook, shape: AvatarShape, pose: ArtPose, palette: AvatarPalette): ArtScene {
    val pen = Pen(palette)
    when (look) {
        AvatarLook.Cubby -> pen.cubby(pose, shape)
        AvatarLook.Sprout -> pen.sprout(pose)
        AvatarLook.Moss -> pen.moss(pose)
        AvatarLook.Wren -> pen.wren(pose)
        AvatarLook.Cap -> pen.cap(pose)
        AvatarLook.Bloom -> pen.bloom(pose)
        AvatarLook.Bolt -> pen.bolt(pose)
        AvatarLook.Leo -> pen.leo(pose)
        AvatarLook.Pup -> pen.pup(pose)
    }
    return ArtScene(look, pen.nodes)
}

// ---- Motion (the CSS block of companion-looks.js) ----

/** One transform sample; translations of whole-look motion are fractions of the avatar box. */
internal data class Motion(val tx: Float = 0f, val ty: Float = 0f, val rot: Float = 0f, val sx: Float = 1f, val sy: Float = 1f, val opacity: Float = 1f)

private val EASE_IN_OUT: Easing = CubicBezierEasing(.42f, 0f, .58f, 1f)
private val EASE_OUT: Easing = CubicBezierEasing(0f, 0f, .58f, 1f)
private fun steps(n: Int) = Easing { f -> min(floor(f * n) / n, 1f) }

/** A CSS keyframe animation; the timing function applies to each keyframe interval. */
internal class Keyframes(val durationMs: Int, val easing: Easing, val frames: List<Pair<Float, Motion>>, val delayMs: Int = 0) {
    fun at(timeMs: Long): Motion {
        val t = timeMs - delayMs
        if (t < 0) return frames.first().second
        val p = (t % durationMs).toFloat() / durationMs
        val i = frames.indexOfLast { it.first <= p }.coerceAtLeast(0)
        if (i >= frames.size - 1) return frames.last().second
        val (p0, a) = frames[i]; val (p1, b) = frames[i + 1]
        val k = easing.transform(if (p1 > p0) (p - p0) / (p1 - p0) else 0f)
        fun l(x: Float, y: Float) = x + (y - x) * k
        return Motion(l(a.tx, b.tx), l(a.ty, b.ty), l(a.rot, b.rot), l(a.sx, b.sx), l(a.sy, b.sy), l(a.opacity, b.opacity))
    }
}

private fun kf(ms: Int, easing: Easing = EASE_IN_OUT, vararg frames: Pair<Float, Motion>) = Keyframes(ms, easing, frames.toList())
private fun r(deg: Float) = Motion(rot = deg)
private fun ty(pct: Float) = Motion(ty = pct / 100f)
private fun s(x: Float, y: Float) = Motion(sx = x, sy = y)
private val Z = Motion()

private fun breathe(ms: Int) = kf(ms, EASE_IN_OUT, 0f to Z, .5f to s(1.012f, 1.028f), 1f to Z)
private fun proud(ms: Int) = kf(ms, EASE_IN_OUT, 0f to Z, .5f to s(1.018f, 1.034f), 1f to Z)
private fun tilt(ms: Int) = kf(ms, EASE_IN_OUT, 0f to Z, .3f to r(-6f), .7f to r(-6f), 1f to Z)
private fun swing(ms: Int, deg: Float, easing: Easing = EASE_IN_OUT) = kf(ms, easing, 0f to r(-deg), .5f to r(deg), 1f to r(-deg))
private fun squash(ms: Int) = kf(ms, EASE_IN_OUT, 0f to Z, .35f to s(1.07f, .9f), .65f to s(.96f, 1.06f), 1f to Z)

/** Whole-look motion per look and state; null is still (waiting and blocked are always still). */
internal fun lookMotion(look: AvatarLook, state: CompanionState): Keyframes? = when (state) {
    CompanionState.Waiting, CompanionState.Blocked -> null
    else -> when (look) {
        AvatarLook.Sprout -> when (state) {
            CompanionState.Idle -> breathe(3600); CompanionState.Thinking -> tilt(3000)
            CompanionState.Working -> swing(600, 2.5f)
            else -> kf(1600, EASE_IN_OUT, 0f to Z, .25f to Motion(ty = -.05f, sx = 1.02f, sy = 1.04f), .6f to Z, 1f to Z)
        }
        AvatarLook.Moss -> when (state) {
            CompanionState.Idle -> breathe(5500)
            CompanionState.Thinking -> kf(5000, EASE_IN_OUT, 0f to Z, .5f to r(-2f), 1f to Z)
            CompanionState.Working -> swing(2800, 1.4f)
            else -> kf(2600, EASE_IN_OUT, 0f to Z, .3f to ty(1.6f), .6f to ty(-1f), 1f to Z)
        }
        AvatarLook.Wren -> when (state) {
            CompanionState.Idle -> kf(2800, EASE_IN_OUT, 0f to Z, .08f to r(5f), .16f to r(-2f), .22f to r(3f), .3f to Z, 1f to Z)
            CompanionState.Thinking -> kf(2600, EASE_IN_OUT, 0f to Z, .15f to r(-9f), .45f to r(-9f), .55f to r(7f), .85f to r(7f), 1f to Z)
            CompanionState.Working -> kf(700, EASE_IN_OUT, 0f to Z, .4f to ty(-7f), .6f to ty(-7f), 1f to Z)
            else -> kf(1600, EASE_OUT, 0f to Z, .12f to ty(-10f), .24f to Z, .34f to ty(-6f), .45f to Z, 1f to Z)
        }
        AvatarLook.Cap -> when (state) {
            CompanionState.Idle -> swing(3400, 2.2f); CompanionState.Thinking -> tilt(3200)
            CompanionState.Working -> squash(700); else -> squash(1300)
        }
        AvatarLook.Bloom -> when (state) {
            CompanionState.Idle -> swing(4200, 3.5f); CompanionState.Thinking -> tilt(3600)
            CompanionState.Working -> swing(2200, 3.5f)
            else -> kf(1800, EASE_IN_OUT, 0f to Z, .4f to s(1.06f, 1.06f), 1f to Z)
        }
        AvatarLook.Bolt -> when (state) {
            CompanionState.Idle -> kf(3000, LinearEasing, 0f to Z, .9f to Z, .92f to Motion(tx = .006f, ty = -.006f),
                .94f to Motion(tx = -.006f), .96f to Motion(tx = .004f, ty = -.004f), 1f to Z)
            CompanionState.Thinking -> kf(2000, steps(4), 0f to r(-3f), .5f to r(3f), 1f to r(-3f))
            CompanionState.Working -> kf(1600, EASE_IN_OUT, 0f to Motion(tx = -.04f), .5f to Motion(tx = .04f), 1f to Motion(tx = -.04f))
            else -> kf(900, EASE_IN_OUT, 0f to Z, .25f to r(-5f), .75f to r(5f), 1f to Z)
        }
        AvatarLook.Pup -> when (state) {
            CompanionState.Idle -> breathe(3000)
            CompanionState.Thinking -> kf(3000, EASE_IN_OUT, 0f to Z, .2f to r(-10f), .55f to r(-10f), .65f to r(6f), .9f to r(6f), 1f to Z)
            CompanionState.Working -> kf(360, EASE_IN_OUT, 0f to Z, .5f to ty(-3f), 1f to Z)
            else -> kf(1000, EASE_IN_OUT, 0f to Z, .15f to s(1.06f, .93f), .45f to Motion(ty = -.11f, sx = .97f, sy = 1.05f), .75f to s(1.03f, .97f), 1f to Z)
        }
        AvatarLook.Leo -> when (state) {
            CompanionState.Idle -> proud(4800)
            CompanionState.Thinking -> kf(4400, EASE_IN_OUT, 0f to Z, .25f to r(-2.5f), .75f to r(2.5f), 1f to Z)
            CompanionState.Working -> proud(2400)
            else -> kf(2400, EASE_IN_OUT, 0f to Z, .5f to Motion(ty = -.02f, rot = -2f), 1f to Z)
        }
        AvatarLook.Cubby -> when (state) {
            CompanionState.Thinking -> tilt(2800)
            CompanionState.Done -> kf(1400, EASE_IN_OUT, 0f to Z, .35f to Motion(ty = -.12f, rot = -12f), .65f to r(5f), .8f to Z, 1f to Z)
            else -> null // Cubby's own float is its part animation.
        }
    }
}

/** Part animations; translations here are view-box units. Null is still. */
internal fun partMotion(part: ArtPart, state: CompanionState): Keyframes? {
    val s = state
    return when (part) {
        ArtPart.Wag -> when (s) {
            CompanionState.Blocked -> null
            CompanionState.Working, CompanionState.Done -> swing(450, 14f)
            else -> swing(1600, 14f)
        }
        ArtPart.FlapL -> if (s == CompanionState.Working) kf(500, EASE_IN_OUT, 0f to Z, .5f to r(18f), 1f to Z) else null
        ArtPart.FlapR -> if (s == CompanionState.Working) kf(500, EASE_IN_OUT, 0f to Z, .5f to r(-18f), 1f to Z) else null
        ArtPart.ToolL, ArtPart.ToolR -> if (s == CompanionState.Working) swing(600, 10f) else null
        ArtPart.SproutLeaves -> when (s) {
            CompanionState.Idle, CompanionState.Thinking -> swing(3200, 6f)
            CompanionState.Working, CompanionState.Done -> swing(700, 6f)
            else -> null
        }
        ArtPart.CubbyHover -> when (s) {
            CompanionState.Blocked -> null
            CompanionState.Working -> kf(1000, EASE_IN_OUT, 0f to Z, .5f to Motion(ty = -1.2f), 1f to Z)
            else -> kf(2600, EASE_IN_OUT, 0f to Z, .5f to Motion(ty = -1.2f), 1f to Z)
        }
        ArtPart.CubbyWave -> if (s == CompanionState.Waiting) swing(1000, 12f) else null
        ArtPart.MossGlow -> if (s == CompanionState.Working) kf(1100, EASE_IN_OUT, 0f to Z, .5f to Motion(opacity = .55f), 1f to Z) else null
        ArtPart.BloomPetals -> if (s == CompanionState.Working) kf(6000, LinearEasing, 0f to Z, 1f to r(360f)) else null
        ArtPart.CapBob -> null // `capBob` has no animation rule in the mockup.
    }
}

// ---- Drawing ----

/** Draw-thread caches (HashMap: values may be null). */
private val lookMotions = HashMap<Pair<AvatarLook, CompanionState>, Keyframes?>()
private val partMotionCache = HashMap<CompanionState, Map<ArtPart, Keyframes?>>()
private fun partMotions(state: CompanionState) = partMotionCache.getOrPut(state) { ArtPart.entries.associateWith { partMotion(it, state) } }

private class DrawEnv(val state: CompanionState, val timeMs: Long?, val parts: Map<ArtPart, Keyframes?>)

private fun DrawScope.drawNodes(nodes: List<ArtNode>, env: DrawEnv, opacity: Float) {
    for (node in nodes) when (node) {
        is ArtDraw -> {
            if (node.flow) {
                // `cubbyFlow`: data pulses along the grooves while working only.
                val t = env.timeMs ?: continue
                if (env.state != CompanionState.Working) continue
                val phase = (((-4.6f * ((t % 800L) / 800f)) % 4f) + 4f) % 4f
                drawPath(node.path, node.stroke!!.let { it.copy(alpha = it.alpha * opacity) },
                    style = Stroke(node.width, cap = StrokeCap.Round, pathEffect = PathEffect.dashPathEffect(floatArrayOf(1.2f, 2.8f), phase)))
                continue
            }
            node.fill?.let { drawPath(node.path, it.copy(alpha = it.alpha * opacity)) }
            node.stroke?.let { drawPath(node.path, it.copy(alpha = it.alpha * opacity), style = Stroke(node.width, cap = StrokeCap.Round, join = StrokeJoin.Round)) }
        }
        is ArtGroup -> {
            val motion = node.part?.let { part -> env.timeMs?.let { t -> env.parts[part]?.at(t) } }
            withTransform({
                val origin = node.origin ?: Offset.Zero
                if (motion != null) {
                    translate(origin.x + motion.tx, origin.y + motion.ty)
                    if (motion.rot != 0f) rotate(motion.rot, Offset.Zero)
                    if (motion.sx != 1f || motion.sy != 1f) scale(motion.sx, motion.sy, Offset.Zero)
                    translate(-origin.x, -origin.y)
                }
                if (node.ops.isNotEmpty()) {
                    // A CSS transform-origin also applies to the transform attribute (cubbyShape's squash).
                    translate(origin.x, origin.y)
                    for (op in node.ops) when (op) {
                        is ArtOp.Translate -> translate(op.x, op.y)
                        is ArtOp.Scale -> scale(op.sx, op.sy, Offset.Zero)
                        is ArtOp.Rotate -> rotate(op.deg, Offset(op.cx, op.cy))
                    }
                    translate(-origin.x, -origin.y)
                }
            }) { drawNodes(node.children, env, opacity * (motion?.opacity ?: 1f)) }
        }
    }
}

/** Draws [scene] in the avatar box (`preserveAspectRatio` meet), with whole-look and part motion at [timeMs] (null = still). */
internal fun DrawScope.drawCompanionScene(scene: ArtScene, state: CompanionState, timeMs: Long?) {
    val vb = scene.look.viewBox
    val w = size.width; val h = size.height
    val k = min(w / vb[2], h / vb[3])
    val ox = (w - vb[2] * k) / 2f - vb[0] * k; val oy = (h - vb[3] * k) / 2f - vb[1] * k
    val whole = timeMs?.let { t -> lookMotions.getOrPut(scene.look to state) { lookMotion(scene.look, state) }?.at(t) }
    val env = DrawEnv(state, timeMs, if (timeMs == null) emptyMap() else partMotions(state))
    withTransform({
        if (whole != null) {
            // `transform-origin: 50% 96%` of the avatar box; percentages are of the box.
            val px = w * .5f; val py = h * .96f
            translate(px + whole.tx * w, py + whole.ty * h)
            if (whole.rot != 0f) rotate(whole.rot, Offset.Zero)
            if (whole.sx != 1f || whole.sy != 1f) scale(whole.sx, whole.sy, Offset.Zero)
            translate(-px, -py)
        }
        translate(ox, oy)
        scale(k, k, Offset.Zero)
    }) { drawNodes(scene.nodes, env, 1f) }
}

// ---- Composable ----

/** Companion appearance prefs (contract §5): device-local, see [AppearanceSettings]. */
internal data class CompanionArtPrefs(val matchThemeColors: Boolean = true, val reduceMotion: Boolean = false, val headerScope: Boolean = false)

@Composable
internal fun companionArtPrefs(): CompanionArtPrefs {
    val settings = LocalAppearanceSettings.current
    return CompanionArtPrefs(settings?.companionMatchTheme ?: true, settings?.companionReduceMotion ?: false, settings?.companionHeaderScope ?: false)
}

/** The `reduce_motion` pref, or the system's animator scale at 0 ("Remove animations"). */
@Composable
internal fun companionMotionReduced(): Boolean {
    val context = LocalContext.current
    val pref = companionArtPrefs().reduceMotion
    val system = remember(context) {
        try { android.provider.Settings.Global.getFloat(context.contentResolver, android.provider.Settings.Global.ANIMATOR_DURATION_SCALE, 1f) == 0f }
        catch (_: Exception) { false }
    }
    return pref || system
}

/** Avatar label for TalkBack: "Juniper, Moss look, working". */
internal fun companionAvatarLabel(name: String?, look: AvatarLook, state: CompanionState): String =
    listOfNotNull(name?.trim()?.takeIf { it.isNotEmpty() }, "${look.label} look", state.label).joinToString(", ")

/**
 * One companion avatar. [look]/[shape]/[color] are the stored strings (unknown values fall back to
 * Cubby / cube / auto). Badges follow the mockup: blocked "!", done "✓", waiting "•", thinking dots.
 */
@Composable
internal fun CompanionAvatar(
    look: String?,
    state: CompanionState,
    modifier: Modifier = Modifier,
    size: Dp = 72.dp,
    shape: String? = null,
    color: String? = null,
    failure: Boolean = false,
    description: String? = null,
    badges: Boolean = true,
    /** A still pose even when motion is allowed (small list icons). */
    still: Boolean = false,
) {
    val lookV = AvatarLook.of(look)
    val shapeV = AvatarShape.of(shape)
    val prefs = companionArtPrefs()
    val palette = avatarPalette(VerdeColors, lookV, color, prefs.matchThemeColors)
    val scene = remember(lookV, shapeV, state.pose, palette) { buildCompanionScene(lookV, shapeV, state.pose, palette) }
    val reduced = companionMotionReduced()
    val clock = remember { mutableLongStateOf(0L) }
    val animate = !still && !reduced && state != CompanionState.Blocked
    LaunchedEffect(animate) {
        if (!animate) return@LaunchedEffect
        val start = withInfiniteAnimationFrameMillis { it }
        while (true) withInfiniteAnimationFrameMillis { clock.longValue = it - start }
    }
    val ring = VerdeColors.Background
    val muted = VerdeColors.Muted
    val warning = palette.warning; val danger = palette.danger; val accent = palette.accent
    Canvas(modifier.size(size).semantics { if (description != null) contentDescription = description }) {
        val t = if (animate) clock.longValue else null
        drawCompanionScene(scene, state, t)
        if (!badges) return@Canvas
        val sz = this.size.minDimension
        val px = 1.dp.toPx()
        val badge = when {
            failure || state == CompanionState.Blocked -> danger
            state == CompanionState.Done -> accent
            state == CompanionState.Waiting -> warning
            else -> null
        }
        if (badge != null) {
            val d = max(sz * .36f, 12 * px)
            val center = Offset(this.size.width + 3 * px - d / 2f, this.size.height + 2 * px - d / 2f)
            drawCircle(ring, d / 2f + 2 * px, center)
            drawCircle(badge, d / 2f, center)
            val ink = Color(0xFF111111); val u = d / 10f
            when {
                failure || state == CompanionState.Blocked -> {
                    drawLine(ink, center + Offset(0f, -2.6f * u), center + Offset(0f, 1f * u), 1.6f * u, StrokeCap.Round)
                    drawCircle(ink, .9f * u, center + Offset(0f, 3f * u))
                }
                state == CompanionState.Done -> drawPath(Path().apply {
                    moveTo(center.x - 2.6f * u, center.y); lineTo(center.x - .6f * u, center.y + 2f * u); lineTo(center.x + 2.8f * u, center.y - 2.2f * u)
                }, ink, style = Stroke(1.5f * u, cap = StrokeCap.Round, join = StrokeJoin.Round))
                else -> drawCircle(ink, 1.6f * u, center)
            }
        }
        if (state == CompanionState.Thinking) {
            // Three 4px dots at the top right, blinking 1.2 s with .2 s offsets.
            val dot = 4 * px; val gap = 2 * px
            val x0 = this.size.width + 6 * px - (dot * 3 + gap * 2)
            for (i in 0..2) {
                val a = if (t == null) 1f else Keyframes(1200, EASE_IN_OUT, listOf(0f to Motion(opacity = .2f), .5f to Z, 1f to Motion(opacity = .2f)), i * 200).at(t).opacity
                drawCircle(muted.copy(alpha = a), dot / 2f, Offset(x0 + i * (dot + gap) + dot / 2f, -4 * px + dot / 2f))
            }
        }
    }
}

/** What an avatar wears: the stored look/shape/color strings of one companion. */
internal data class AvatarSpec(val look: String = "cubby", val shape: String = "cube", val color: String = "auto") {
    val label: String get() = AvatarLook.of(look).label
}

@Composable
internal fun CompanionAvatar(spec: AvatarSpec, state: CompanionState, modifier: Modifier = Modifier, size: Dp = 72.dp,
    failure: Boolean = false, description: String? = null, badges: Boolean = true, still: Boolean = false) =
    CompanionAvatar(spec.look, state, modifier, size, spec.shape, spec.color, failure, description, badges, still)

package dev.verdeai.app

import androidx.compose.ui.graphics.Color
import org.junit.Assert.*
import org.junit.Test

/** Colour, shape and look fallbacks, poles and motion tables of the v2 art (pure, no Android). */
class CompanionArtTest {
    private val dark = VerdePalette()
    private val light = VerdePalette(dark = false, Background = Color(0xFFEDF1EF), Text = Color(0xFF0F1715), PanelMuted = Color(0xFFDCE2DF),
        Border = Color(0xFFA6D4B8), Accent = Color(0xFF15803D), Warning = Color(0xFFB45309), Danger = Color(0xFFC4302B))

    @Test fun unknownLooksAndShapesFallBackToCubbyAndCube() {
        assertEquals(AvatarLook.Cubby, AvatarLook.of("mochi"))
        assertEquals(AvatarLook.Cubby, AvatarLook.of(null))
        assertEquals(AvatarLook.Cubby, AvatarLook.of("vireo")) // v1 is gone
        assertEquals(AvatarLook.Leo, AvatarLook.of("leo"))
        assertEquals(AvatarShape.Cube, AvatarShape.of("star"))
        assertEquals(AvatarShape.Cube, AvatarShape.of(""))
        assertEquals(AvatarShape.House, AvatarShape.of("house"))
        assertEquals("Pentagon", AvatarShape.House.label)
    }

    @Test fun pickerOrderMatchesTheContract() {
        assertEquals(listOf("cubby", "sprout", "moss", "wren", "cap", "bloom", "bolt", "leo", "pup"), AvatarLook.entries.map { it.id })
        assertEquals(listOf("cube", "circle", "blob", "square", "sparkle", "clover", "heart", "flower", "drop", "pill", "triangle", "house", "cog", "hexagon"),
            AvatarShape.entries.map { it.id })
        assertEquals(12, COMPANION_SWATCHES.size)
    }

    @Test fun unknownColorsReadAsAutoAndMatchThemeOffMakesAutoOriginal() {
        assertEquals("auto", effectiveAvatarColor("auto", true))
        assertEquals("auto", effectiveAvatarColor("rainbow", true))
        assertEquals("auto", effectiveAvatarColor("#12345", true))
        assertEquals("auto", effectiveAvatarColor(null, true))
        assertEquals("#ff3b3b", effectiveAvatarColor("#FF3B3B", true))
        assertEquals("original", effectiveAvatarColor("original", true))
        assertEquals("original", effectiveAvatarColor("auto", false))
        assertEquals("original", effectiveAvatarColor("garbage", false))
        // A pinned colour is the user's choice; the global pref only affects Auto.
        assertEquals("#0a84ff", effectiveAvatarColor("#0a84ff", false))
    }

    @Test fun originalPinsTheLegacyPaletteWhateverTheTheme() {
        assertEquals(ORIGINAL_AVATAR_PALETTE, avatarPalette(light, AvatarLook.Moss, "original", true))
        assertEquals(ORIGINAL_AVATAR_PALETTE, avatarPalette(light, AvatarLook.Moss, "auto", false))
        assertEquals(Color(0xFF50C878), ORIGINAL_AVATAR_PALETTE.accent)
    }

    @Test fun hexPinsTheLooksKeyRole() {
        val blue = Color(0xFF0A84FF)
        assertEquals(blue, avatarPalette(dark, AvatarLook.Cubby, "#0a84ff", true).accent)
        assertEquals(blue, avatarPalette(dark, AvatarLook.Cap, "#0a84ff", true).danger)
        assertEquals(dark.Accent, avatarPalette(dark, AvatarLook.Cap, "#0a84ff", true).accent)
        for (look in listOf(AvatarLook.Bloom, AvatarLook.Bolt, AvatarLook.Leo, AvatarLook.Pup))
            assertEquals(blue, avatarPalette(dark, look, "#0a84ff", true).warning)
        // A bad hex reads as Auto.
        assertEquals(themeAvatarPalette(dark), avatarPalette(dark, AvatarLook.Cubby, "#zzzzzz", true))
    }

    @Test fun polesFlipOnLightThemes() {
        val d = themeAvatarPalette(dark)
        assertEquals(dark.Background, d.dark)
        assertEquals(dark.Text, d.light)
        val l = themeAvatarPalette(light)
        assertEquals(Color.White, l.light)
        // --cmp-dark = mix(text, #000, .25): darker than the text.
        assertTrue(l.dark.red <= light.Text.red && l.dark.green <= light.Text.green)
        assertEquals(cssMix(light.Text, light.Background, .55f), l.muted)
        assertEquals(cssMix(light.Accent, light.Text, .5f), l.border)
    }

    @Test fun cssMixMatchesColorMix() {
        val m = cssMix(Color.Black, Color.White, .25f)
        assertEquals(.25f, m.red, .01f)
        // Mixing with transparent premultiplies like the browser.
        val half = cssMix(Color.Red, Color.Transparent, .5f)
        assertEquals(1f, half.red, .01f)
        assertEquals(.5f, half.alpha, .01f)
    }

    @Test fun shapeTabOnlyForCubby() {
        assertEquals(AppearanceTab.entries, appearanceTabs("cubby"))
        assertEquals(listOf(AppearanceTab.Look, AppearanceTab.Color), appearanceTabs("leo"))
        assertEquals(AppearanceTab.entries, appearanceTabs("unknown")) // falls back to Cubby
        assertEquals("Cubby · Hexagon · Auto · follows theme", appearanceCaption(AvatarSpec("cubby", "hexagon", "auto"), true))
        assertEquals("Leo · Custom #ff3b3b", appearanceCaption(AvatarSpec("leo", "hexagon", "#ff3b3b"), true))
        assertEquals("Moss · Auto · Original (theme matching off)", appearanceCaption(AvatarSpec("moss"), false))
    }

    @Test fun blockedAndWaitingAreStillAndEveryOtherStateMovesOrHovers() {
        for (look in AvatarLook.entries) {
            assertNull(lookMotion(look, CompanionState.Blocked))
            assertNull(lookMotion(look, CompanionState.Waiting))
        }
        assertNotNull(lookMotion(AvatarLook.Bolt, CompanionState.Working))
        assertNull(lookMotion(AvatarLook.Cubby, CompanionState.Idle)) // Cubby hovers via its part animation
        assertNotNull(partMotion(ArtPart.CubbyHover, CompanionState.Idle))
        assertNull(partMotion(ArtPart.CubbyHover, CompanionState.Blocked))
        assertNull(partMotion(ArtPart.Wag, CompanionState.Blocked))
        assertNotNull(partMotion(ArtPart.CubbyWave, CompanionState.Waiting))
        assertNull(partMotion(ArtPart.FlapL, CompanionState.Idle))
        assertNotNull(partMotion(ArtPart.FlapL, CompanionState.Working))
    }

    @Test fun keyframesInterpolateAndLoop() {
        val tilt = lookMotion(AvatarLook.Sprout, CompanionState.Thinking)!! // 3 s, 0 → -6° at 30%
        assertEquals(0f, tilt.at(0).rot, .001f)
        assertEquals(-6f, tilt.at(900).rot, .001f)
        assertEquals(-6f, tilt.at(1500).rot, .001f)
        assertEquals(-6f, tilt.at(3900).rot, .001f) // loops
        val hop = lookMotion(AvatarLook.Wren, CompanionState.Working)!!
        assertEquals(-.07f, hop.at(350).ty, .001f)
    }

    @Test fun avatarLabelNamesTheCompanionLookAndState() {
        assertEquals("Juniper, Moss look, working", companionAvatarLabel("Juniper", AvatarLook.Moss, CompanionState.Working))
        assertEquals("Cubby look, needs you", companionAvatarLabel(" ", AvatarLook.Cubby, CompanionState.Waiting))
    }

    @Test fun parsesTheCompanionPushObjectLeniently() {
        fun parse(json: String) = parsePushCompanion(dev.verdeai.core.CoreJson.parseToJsonElement(json))
        val c = parse("""{"kind":"completed","companion":{"id":"cmp_1","name":"Juniper","look":"leo","shape":"cube","color":"#ff3b3b",
            "crew":{"title":"Fix CI","workspace_id":"w"},"future":1}}""")!!
        assertEquals(PushCompanion("cmp_1", "Juniper", "leo", "cube", "#ff3b3b", "Fix CI"), c)
        assertEquals("Juniper · Fix CI", c.title)
        assertEquals("Juniper", parse("""{"companion":{"id":"x","name":"Juniper","crew":"  "}}""")!!.title)
        assertEquals(AvatarSpec("cubby", "cube", "auto"), parse("""{"companion":{"id":"x","name":"Pip"}}""")!!.spec)
        assertNull(parse("""{"kind":"completed"}"""))
        assertNull(parse("""{"companion":{"name":"No id"}}"""))
        assertNull(parse("""{"companion":"cmp_1"}"""))
        // An unnamed companion reads as its look.
        assertEquals("Leo", PushCompanion("x", "", "leo").title)
    }

    @Test fun avatarCacheKeysDifferByWhatTheAvatarWearsAndItsColours() {
        val palette = themeAvatarPalette(VerdePalette())
        val base = avatarCacheKey(AvatarSpec("cubby", "cube", "auto"), palette, 192)
        assertEquals(base, avatarCacheKey(AvatarSpec("cubby", "cube", "AUTO"), palette, 192))
        assertNotEquals(base, avatarCacheKey(AvatarSpec("cubby", "heart", "auto"), palette, 192))
        assertNotEquals(base, avatarCacheKey(AvatarSpec("leo", "cube", "auto"), palette, 192))
        assertNotEquals(base, avatarCacheKey(AvatarSpec("cubby", "cube", "#ff3b3b"), palette, 192))
        assertNotEquals(base, avatarCacheKey(AvatarSpec("cubby", "cube", "auto"), ORIGINAL_AVATAR_PALETTE, 192))
        // Unknown values key as their fallbacks.
        assertEquals(base, avatarCacheKey(AvatarSpec("dragon", "star", "auto"), palette, 192))
    }

    @Test fun theCompanionNotificationNameIsNeverDoubled() {
        assertEquals("Juniper", companionNotificationTitle("Juniper", "Juniper"))
        assertEquals("Juniper \u00b7 Fix CI", companionNotificationTitle("Juniper", "Juniper \u00b7 Fix CI"))
        assertEquals("Juniper: Fix the build", companionNotificationTitle("Juniper", "Fix the build"))
    }
}

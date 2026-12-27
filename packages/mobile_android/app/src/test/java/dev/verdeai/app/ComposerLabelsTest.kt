package dev.verdeai.app

import dev.verdeai.core.ChatChoice
import dev.verdeai.core.ChatMention
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** S5: chips name their resolved value; `/` and `@` lists are deduplicated. */
class ComposerLabelsTest {
    private val access = listOf(ChatChoice("supervised", "Supervised"), ChatChoice("full_access", "Full access"))

    @Test fun accessChipShowsTheResolvedMode() {
        assertEquals("Supervised", accessValueLabel(access, "supervised"))
        assertEquals("Full access", accessValueLabel(access, "full_access"))
        // Unset access runs as full access on the host (the core sends none; thread_create defaults to full_access).
        assertEquals("Default · Full access", accessValueLabel(access, null))
        assertEquals("Default · Full access", accessValueLabel(access, ""))
        assertEquals("full_access", effectiveAccess(null))
        assertEquals("supervised", effectiveAccess("supervised"))
        assertEquals("Default", accessValueLabel(emptyList(), null))
        assertTrue(accessIsFull(access, "full_access"))
        assertTrue(accessIsFull(access, null))
        assertFalse(accessIsFull(access, "supervised"))
    }

    @Test fun slashCommandsAreDeduplicatedAndFiltered() {
        val catalog = List(5) { ChatChoice("code-review", "/code-review") } +
            listOf(ChatChoice("compact", "compact"), ChatChoice("off", "/clear", enabled = false))
        assertEquals(listOf("/code-review", "/compact"), slashSuggestions(catalog, ""))
        assertEquals(listOf("/compact"), slashSuggestions(catalog, "COM"))
    }

    @Test fun mentionsShowFileNameThenFolder() {
        val mentions = listOf(ChatMention("src/reconnect.ts", "reconnect.ts"), ChatMention("src/reconnect.ts", "reconnect.ts"),
            ChatMention("README.md", "README.md"))
        assertEquals(listOf("reconnect.ts" to "src", "README.md" to null), mentionSuggestions(mentions))
    }

    @Test fun defaultModelAndEffortNameWhatTheyResolveTo() {
        val models = listOf(ChatChoice("default", "Default"), ChatChoice("sonnet", "Sonnet 5.5"))
        val efforts = listOf(ChatChoice("", "Default"), ChatChoice("high", "High"))
        val known = dev.verdeai.core.ChatCatalogs(models = models, efforts = efforts, default_model_label = "Opus 5.5", default_effort_label = "High")
        val unknown = dev.verdeai.core.ChatCatalogs(models = models, efforts = efforts)
        val none = dev.verdeai.core.ChatSelection()
        assertEquals("Opus 5.5", modelValueLabel(known, none))
        assertEquals("Default", modelValueLabel(unknown, none))
        assertEquals("Sonnet 5.5", modelValueLabel(known, dev.verdeai.core.ChatSelection(model = "sonnet")))
        assertEquals("High", effortValueLabel(known, none))
        assertEquals("Auto", effortValueLabel(unknown, none))
        assertEquals("High", effortValueLabel(known, dev.verdeai.core.ChatSelection(effort = "high")))
        assertEquals("Opus 5.5", compactSettingsLabel(known, none))
        assertEquals("Codex \u00b7 Opus 5.5", compactSettingsLabel(known, none, "codex"))
        assertEquals("Full access", accessChipLabel(access, null))
        assertEquals("Supervised", accessChipLabel(access, "supervised"))
    }

    @Test fun chipsShareOneAbbreviationTable() {
        assertEquals("Med", chipShort(ComposerPicker.Effort, "Medium"))
        assertEquals("Auto", chipShort(ComposerPicker.Effort, "Auto"))
        assertEquals("High", chipShort(ComposerPicker.Effort, "High"))
        assertEquals("Min", chipShort(ComposerPicker.Effort, "Minimal"))
        assertEquals("Ultra", chipShort(ComposerPicker.Effort, "Ultra"))
        assertEquals("Persist", chipShort(ComposerPicker.Effort, "Persistent"))
        assertEquals("Fast", chipShort(ComposerPicker.Speed, "on"))
        assertEquals("Std", chipShort(ComposerPicker.Speed, "off"))
        assertEquals("Ask", chipShort(ComposerPicker.Access, "Supervised"))
        assertEquals("Supervised (not saved yet)", chipShort(ComposerPicker.Access, "Supervised (not saved yet)"))
        assertEquals("Full", chipShort(ComposerPicker.Access, "Full access"))
        assertEquals("GPT-6.1 Sol", chipShort(ComposerPicker.Model, "GPT-6.1 Sol"))
        assertEquals("GPT-6.3 Astra", chipShort(ComposerPicker.Model, "GPT-6.3 Astra"))
        // S35: one wording on both platforms: "<value> (default)", never a bare "Default".
        assertEquals("Auto (default)", pickerRowLabel(ComposerPicker.Effort, ChatChoice("", "Default")))
        // S45: one default model row, "Opus 5.5 (default)"; the explicit "Opus 5.5" row is left out.
        val cat = dev.verdeai.core.ChatCatalogs(models = listOf(ChatChoice("", "Default"), ChatChoice("opus", "Opus 5.5"), ChatChoice("fable", "Fable 5.1")),
            default_model_label = "Opus 5.5")
        assertEquals("Opus 5.5 (default)", pickerRowLabel(ComposerPicker.Model, ChatChoice("", "Default"), cat))
        assertEquals(listOf("", "fable"), modelChoices(cat).map { it.id })
        assertEquals("", modelCurrent(cat, "opus"))
        assertEquals("fable", modelCurrent(cat, "fable"))
        assertEquals("Default", pickerRowLabel(ComposerPicker.Model, ChatChoice("", "Default"), dev.verdeai.core.ChatCatalogs()))
        assertEquals("Standard (default)", pickerRowLabel(ComposerPicker.Speed, ChatChoice("off", "Normal")))
        assertEquals("Fast", pickerRowLabel(ComposerPicker.Speed, ChatChoice("on", "Fast")))
        assertEquals("Full access (default)", pickerRowLabel(ComposerPicker.Access, ChatChoice("full_access", "Full access")))
        assertEquals("Supervised", pickerRowLabel(ComposerPicker.Access, ChatChoice("supervised", "Supervised")))
        assertEquals("Standard", speedLabel(null))
    }

    /** The host takes 16 attachments per turn (MAX_ATTACHMENTS_PER_TURN); 16 bounded images stay far under its 256 MB. */
    @Test fun sixteenImagesPerMessage() {
        assertEquals(16, ComposerModel.MAX_IMAGES)
        assertTrue(ComposerModel.MAX_IMAGES.toLong() * ComposerModel.MAX_IMAGE_BYTES < 256L * 1024 * 1024)
    }

    /** S44: drafts read "Photo 3 of 16" (Remove "Photo 3 of 16"); a lone image keeps its name; the strip counts them. */
    @Test fun draftImagesHaveDistinctNames() {
        assertEquals(listOf("Photo 1 of 3", "Photo 2 of 3", "Photo 3 of 3"), draftImageNames(listOf("1000001.jpg", "1000002.jpg", "diagram.png")))
        assertEquals("Photo 16 of 16", draftImageNames(List(16) { "photo.jpg" }).last())
        assertEquals(listOf("diagram.png"), draftImageNames(listOf("diagram.png")))
        assertEquals("16 photos", draftImageCount(16))
    }

    /** Any file attaches: files keep their names beside numbered photos, and the count stops saying "photos". */
    @Test fun draftFilesKeepTheirNames() {
        assertEquals(listOf("Photo 1 of 2", "report.pdf", "Photo 2 of 2"),
            draftAttachmentNames(listOf("1000001.jpg" to "image/jpeg", "report.pdf" to "application/pdf", "b.jpg" to "image/jpeg")))
        assertEquals(listOf("notes.txt"), draftAttachmentNames(listOf("notes.txt" to "text/plain")))
        assertEquals("16 photos", draftAttachmentCount(List(16) { "image/jpeg" }))
        assertEquals("1 image", draftAttachmentCount(listOf("image/jpeg"), "image"))
        assertEquals("3 attachments", draftAttachmentCount(listOf("image/jpeg", "application/pdf", "text/plain")))
        assertEquals("1 attachment", draftAttachmentCount(listOf("application/pdf")))
    }

    /** The host takes a one-line name of at most 120 bytes and a plain type; an image type is kept for real images. */
    @Test fun pickedFilesGetSafeNamesAndTypes() {
        assertEquals("Q3 report.pdf", ImageAttachments.fileName(" Q3 report.pdf "))
        assertEquals("a_b_c.txt", ImageAttachments.fileName("a/b\\c.txt"))
        assertEquals("file", ImageAttachments.fileName(null))
        assertEquals("file", ImageAttachments.fileName(".."))
        val long = ImageAttachments.fileName("é".repeat(200) + ".pdf")
        assertTrue(long.toByteArray().size <= 120 && long.endsWith(".pdf"))
        assertEquals("application/pdf", ImageAttachments.fileMime("Application/PDF", "a.pdf"))
        assertEquals("application/octet-stream", ImageAttachments.fileMime("image/svg+xml", "a.svg"))
        assertEquals("application/octet-stream", ImageAttachments.fileMime("text/plain; charset=utf-8", "a.txt"))
        assertEquals(25 * 1024 * 1024, ComposerModel.MAX_FILE_BYTES)
        assertTrue(AttachmentSupport.STAGE_CHUNK_BYTES.toLong() * 4 / 3 < 12L * 1024 * 1024)
    }

    /** S45: the model chip keeps both ends with no space beside the ellipsis ("GPT…Sol"). */
    @Test fun modelNameMiddleTruncatesWithoutSpaces() {
        val width = { t: String -> t.length.toFloat() }
        assertEquals("GPT-6.1 Sol", middleFit("GPT-6.1 Sol", 20f, width))
        assertEquals("GPT…Sol", middleFit("GPT-6.1 Sol", 7f, width))
    }

    @Test fun explicitCatalogWithoutADefaultSentinelStillMarksTheKnownDefault() {
        val catalogs = dev.verdeai.core.ChatCatalogs(
            models = listOf(dev.verdeai.core.ChatChoice("sol", "Sol"), dev.verdeai.core.ChatChoice("astra", "Astra")),
            default_model_label = "Sol",
        )
        assertEquals(listOf("Sol (default)", "Astra"), newChatModelChoices(catalogs, "astra").map { it.label })
        assertEquals("sol", modelCurrent(catalogs, null))
        val laterDefault = catalogs.copy(default_model_label = "Astra")
        assertEquals("astra", modelCurrent(laterDefault, null))
        assertEquals(listOf("Sol", "Astra (default)"), newChatModelChoices(laterDefault, null).map { it.label })
    }
}

package dev.verdeai.app

import androidx.compose.foundation.layout.Row
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.unit.dp
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** Every look × pose × shape builds (all SVG paths parse) and every state renders without hanging. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class CompanionArtSceneTest {
    @get:Rule val compose = createComposeRule()

    private fun count(nodes: List<ArtNode>): Int = nodes.sumOf { if (it is ArtGroup) 1 + count(it.children) else 1 }

    @Test fun everyLookPoseAndShapeBuilds() {
        val palette = themeAvatarPalette(VerdePalette())
        for (look in AvatarLook.entries) for (pose in ArtPose.entries) {
            val scene = buildCompanionScene(look, AvatarShape.Cube, pose, palette)
            assertTrue("$look $pose", count(scene.nodes) > 10)
        }
        val cube = count(buildCompanionScene(AvatarLook.Cubby, AvatarShape.Cube, ArtPose.Idle, palette).nodes)
        for (shape in AvatarShape.entries.drop(1)) {
            val n = count(buildCompanionScene(AvatarLook.Cubby, shape, ArtPose.Approval, palette).nodes)
            assertTrue("$shape", n > 5)
            assertNotEquals("$shape differs from the cube", cube, count(buildCompanionScene(AvatarLook.Cubby, shape, ArtPose.Idle, palette).nodes))
        }
    }

    @Test fun avatarsRenderInEveryStateWithLabels() {
        compose.setContent {
            VerdeTheme {
                Row {
                    CompanionState.entries.forEach { state ->
                        CompanionAvatar("leo", state, size = 40.dp, description = companionAvatarLabel("Pip", AvatarLook.Leo, state))
                    }
                    // Unknown values from a newer peer render as Cubby and don't crash.
                    CompanionAvatar("dragon", CompanionState.Working, size = 40.dp, shape = "star", color = "plaid", description = "unknown")
                }
            }
        }
        compose.waitForIdle()
        compose.onNodeWithContentDescription("Pip, Leo look, working").assertExists()
        compose.onNodeWithContentDescription("unknown").assertExists()
    }
}

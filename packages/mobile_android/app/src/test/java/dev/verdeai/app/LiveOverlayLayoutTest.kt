package dev.verdeai.app

import android.view.ViewGroup
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.layout.boundsInWindow
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w900dp-h1200dp")
class LiveOverlayLayoutTest {
    @get:Rule val compose = createComposeRule()

    @Test fun phoneAndFoldContentDoesNotMoveWhenTheCallOrCaptionsChange() {
        var width by mutableStateOf(390.dp)
        var call by mutableStateOf(false)
        var captions by mutableStateOf(false)
        var underlyingTaps = 0
        val frames = mutableMapOf<String, Rect>()
        lateinit var list: LazyListState
        lateinit var content: ViewGroup
        fun track(name: String) = Modifier.onGloballyPositioned { frames[name] = it.boundsInWindow() }
        val host = LiveBarHost(mutableStateOf<@Composable (Dp) -> Unit>({ top ->
            LiveCallBar(LiveUi(phase = LivePhase.Live, captions = listOf(LiveCaption(false, "Checking the crew."))),
                { 0f }, { 0f }, AvatarSpec("moss"), "Moss", captions,
                onExpand = {}, onSettings = {}, onCaptions = { captions = !captions }, onMute = {},
                onEnd = { call = false }, onRetry = {}, onClose = {}, statusBarHeight = top)
        }))
        compose.setContent {
            VerdeTheme {
                CompositionLocalProvider(LocalLiveBar provides host.takeIf { call }) {
                    Dialog(onDismissRequest = {}, properties = DialogProperties(usePlatformDefaultWidth = false)) {
                        LiveOverModal()
                        content = LocalView.current.rootView.findViewById(android.R.id.content)
                        list = rememberLazyListState(initialFirstVisibleItemIndex = 4, initialFirstVisibleItemScrollOffset = 18)
                        Column(Modifier.requiredWidth(width).fillMaxHeight().statusBarsPadding().navigationBarsPadding()) {
                            Text("Header", track("header").fillMaxWidth().height(56.dp))
                            Text("Chat · Needs you · More", track("tabs").fillMaxWidth().height(48.dp))
                            LazyColumn(state = list, modifier = track("transcript").weight(1f).fillMaxWidth()) {
                                items(60) { Text("Message $it", Modifier.height(48.dp)) }
                            }
                            TextButton(onClick = { underlyingTaps++ }, modifier = Modifier.testTag("underlying-action")) { Text("Underlying action") }
                            OutlinedTextField(value = "Keep my draft", onValueChange = {}, modifier = track("composer").fillMaxWidth())
                        }
                    }
                }
            }
        }
        for (size in listOf(390.dp, 840.dp)) {
            compose.runOnIdle { width = size }
            compose.waitForIdle()
            val baseline = frames.toMap()
            val padding = listOf(content.paddingLeft, content.paddingTop, content.paddingRight, content.paddingBottom)
            val scroll = list.firstVisibleItemIndex to list.firstVisibleItemScrollOffset
            fun assertStable() {
                compose.waitForIdle()
                assertEquals("header, tabs, transcript and composer at width $size", baseline, frames)
                assertEquals(scroll, list.firstVisibleItemIndex to list.firstVisibleItemScrollOffset)
                assertEquals(padding, listOf(content.paddingLeft, content.paddingTop, content.paddingRight, content.paddingBottom))
            }
            compose.runOnIdle { call = true }
            compose.onNodeWithTag(LIVE_CALL_BAR).assertExists()
            assertStable()
            compose.onNodeWithContentDescription("Show captions").performClick()
            compose.onNodeWithTag(LIVE_PILL_CAPTIONS).assertExists()
            assertStable()
            compose.onNodeWithTag("underlying-action").performTouchInput { click() }
            compose.onNodeWithContentDescription("Hide captions").performClick()
            assertStable()
            compose.onNodeWithContentDescription("End live voice").performClick()
            compose.onNodeWithTag(LIVE_CALL_BAR).assertDoesNotExist()
            assertStable()
        }
        assertEquals(2, underlyingTaps)
    }
}

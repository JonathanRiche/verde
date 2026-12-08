package dev.verdeai.app

import android.os.Build
import android.view.WindowManager
import androidx.activity.ComponentActivity
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** Verifies API-level branching for FLAG_SECURE on Android 10 (API 29) vs Android 13+ (API 35). */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [29, 35])
class AppLockWindowTest {
    @Test fun secureWindowFollowsTheSettings() {
        val activity = Robolectric.buildActivity(ComponentActivity::class.java).setup().get()
        fun secure() = activity.window.attributes.flags and WindowManager.LayoutParams.FLAG_SECURE != 0
        applySecureWindow(activity, AppLockState(loaded = true))
        assertTrue(secure())
        applySecureWindow(activity, AppLockState(loaded = true, settings = LockSettings(secure_screen = false)))
        assertFalse(secure())
        applySecureWindow(activity, AppLockState(loaded = true, settings = LockSettings(enabled = true, secure_screen = false)))
        // Android 13+ hides just the recents preview; older versions need FLAG_SECURE for it.
        assertEquals(Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU, secure())
        applySecureWindow(activity, AppLockState(loaded = true, available = false, settings = LockSettings(enabled = true, secure_screen = false)))
        assertFalse(secure())
    }
}

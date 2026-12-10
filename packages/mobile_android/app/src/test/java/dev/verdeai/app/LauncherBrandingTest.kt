package dev.verdeai.app

import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.drawable.AdaptiveIconDrawable
import android.graphics.drawable.VectorDrawable
import androidx.core.content.ContextCompat
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

/**
 * Verifies the merged Android manifest, launcher label/icon resolution, and adaptive/monochrome
 * vector drawables while preserving the fixed `dev.verdeai.app` application ID.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class LauncherBrandingTest {
    @Test fun packageIdLauncherLabelAndIconResolveToVerde() {
        val context = RuntimeEnvironment.getApplication()
        val pm = context.packageManager

        assertEquals("dev.verdeai.app", context.packageName)
        assertEquals("verde", context.getString(R.string.app_name))
        assertEquals("verde", context.applicationInfo.loadLabel(pm).toString())

        val launcherIntent = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER).setPackage(context.packageName)
        val activities = pm.queryIntentActivities(launcherIntent, 0)
        assertEquals(1, activities.size)
        val main = activities.single().activityInfo
        assertEquals("dev.verdeai.app.MainActivity", main.name)
        assertEquals("verde", main.loadLabel(pm).toString())
        assertEquals(R.mipmap.ic_launcher, main.icon)
        assertEquals(R.mipmap.ic_launcher, context.applicationInfo.icon)
    }

    @Test fun adaptiveLauncherIconsAndNotificationIconInflateAsCrispVectors() {
        val context = RuntimeEnvironment.getApplication()

        for (resId in listOf(R.mipmap.ic_launcher, R.mipmap.ic_launcher_round)) {
            val drawable = ContextCompat.getDrawable(context, resId)
            assertTrue("Expected AdaptiveIconDrawable for $resId", drawable is AdaptiveIconDrawable)
            val adaptive = drawable as AdaptiveIconDrawable
            assertNotNull(adaptive.background)
            assertTrue(adaptive.foreground is VectorDrawable)
            assertTrue(adaptive.monochrome is VectorDrawable)

            val bmp = Bitmap.createBitmap(108, 108, Bitmap.Config.ARGB_8888)
            adaptive.setBounds(0, 0, 108, 108)
            adaptive.draw(Canvas(bmp))
            assertEquals(108, bmp.width)
            assertEquals(108, bmp.height)
            bmp.recycle()
        }

        val notif = ContextCompat.getDrawable(context, R.drawable.ic_notification)
        assertTrue(notif is VectorDrawable)
        assertEquals(24, notif!!.intrinsicWidth)
        assertEquals(24, notif.intrinsicHeight)
    }
}

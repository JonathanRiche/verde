package dev.verdeai.app

import dev.verdeai.core.CoreJson
import dev.verdeai.core.Event
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment

@RunWith(RobolectricTestRunner::class)
class ClientInfoReporterTest {
    @Test fun permissionDistinguishesUndecidedFromDenied() {
        assertEquals("granted", notificationPermission(allowed = true, asked = false))
        assertEquals("not_determined", notificationPermission(allowed = false, asked = false))
        assertEquals("denied", notificationPermission(allowed = false, asked = true))
    }

    @Test fun recordCarriesOnlyTheAllowlist() {
        val record = clientInfoRecord(RuntimeEnvironment.getApplication(), appLockEnabled = true,
            notificationsAllowed = false, notificationsAsked = true)
        assertEquals(BuildConfig.VERSION_NAME, record.appVersion)
        assertEquals(BuildConfig.VERSION_CODE.toString(), record.build)
        assertTrue(record.osVersion.startsWith("Android "))
        val json = Json.parseToJsonElement(CoreJson.encodeToString<Event>(record.event(1, 2))).jsonObject
        assertEquals("client_info", json["type"]!!.jsonPrimitive.content)
        assertEquals("android", json["platform"]!!.jsonPrimitive.content)
        assertEquals("denied", json["notification_permission"]!!.jsonPrimitive.content)
        assertEquals("true", json["app_lock_enabled"]!!.jsonPrimitive.content)
        val allowed = setOf("type", "api_version", "now_ms", "wall_time_ms", "platform", "app_version", "build",
            "os_version", "device_model", "locale", "notification_permission", "app_lock_enabled",
            "background_restricted", "battery_optimized", "companion_bubble")
        assertTrue("unexpected keys: ${json.keys - allowed}", (json.keys - allowed).isEmpty())
        assertFalse((json as JsonObject).containsKey("device_id"))
    }
}

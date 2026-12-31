package dev.verdeai.app

import android.content.Intent
import android.net.Uri
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk=[35])
class PairIntentTest {
    @Test fun consumesViewDataOnceAndIgnoresOtherActions() {
        val intent = Intent(Intent.ACTION_VIEW, Uri.parse("verde://pair#fixture"))
        assertNotNull(takePairLink(intent))
        assertNull(intent.data)
        assertNull(takePairLink(intent))
        val other = Intent(Intent.ACTION_SEND, Uri.parse("verde://pair#fixture"))
        assertNull(takePairLink(other))
        assertNull(other.data)
    }
    @Test fun onlyAcceptsVerdeOpenLinksAndIgnoresHostOverrides() {
        val slug = "k7m2q9xw4t"
        val route = "verde://links/open"
        assertEquals(slug, verdeLinkSlug(Uri.parse("$route?host_id=other&slug=$slug&origin=https://other.invalid")))
        assertEquals("my-portfolio-k3x9q2ab", verdeLinkSlug(Uri.parse("$route?slug=my-portfolio-k3x9q2ab")))
        for (bad in listOf("my-portfolio", "my-portfolio-k3x9q2a0", "My-site-k3x9q2ab", "-site-k3x9q2ab", "my--site-k3x9q2ab", "${"x".repeat(41)}-k3x9q2ab", "my-site-k3x9q2ab%0A")) {
            assertNull(bad, verdeLinkSlug(Uri.parse("$route?slug=$bad")))
        }
        for (bad in listOf("", slug.dropLast(1), slug + "x", slug.uppercase(), "k7m2q9xw4l", "k7m2q9xw40", "$slug%0A", "$slug&slug=$slug")) {
            assertNull(verdeLinkSlug(Uri.parse("$route?slug=$bad")))
        }
        for (bad in listOf("https://links/open", "verde://pair/open", "verde://user@links/open", "verde://links:443/open", "$route/")) {
            assertNull(verdeLinkSlug(Uri.parse("$bad?slug=$slug")))
        }
        assertNull(verdeLinkSlug(Uri.parse(route)))
    }

    @Test fun signInLinksAreNeitherPairingNorOpenLinks() {
        for (link in listOf("verde://signin?runtime_id=a&request_id=b", "verde://signin", "verde://signin?x=1")) {
            assertTrue(link, isSignInLink(link))
            assertFalse(link, isVerdeLink(Uri.parse(link)))
        }
        for (link in listOf("verde://pair#fixture", "verde://links/open?slug=k7m2q9xw4t", "https://signin?runtime_id=a", "signin", "")) {
            assertFalse(link, isSignInLink(link))
        }
    }

    @Test fun acceptsVerifiedHttpsOpenLinks() {
        val route = "https://verdeai.link/open/"
        assertEquals("k7m2q9xw4t", verdeLinkSlug(Uri.parse(route + "k7m2q9xw4t")))
        assertEquals("my-portfolio-k3x9q2ab", verdeLinkSlug(Uri.parse(route + "my-portfolio-k3x9q2ab?utm=x#top")))
        assertTrue(isVerdeLink(Uri.parse(route + "k7m2q9xw4t")))
        assertTrue(isVerdeLink(Uri.parse("verde://links/open?slug=k7m2q9xw4t")))
        assertFalse(isVerdeLink(Uri.parse("https://verdeai.dev/pair")))
        for (bad in listOf("k7m2q9xw4t/", "k7m2q9xw4t/extra", "K7M2Q9XW4T", "my-site-k3x9q2ab%0A", "", "%6b7m2q9xw4t")) {
            assertNull(bad, verdeLinkSlug(Uri.parse(route + bad)))
        }
        for (bad in listOf("http://verdeai.link/open/", "https://k7m2q9xw4t.verdeai.link/open/", "https://verdeai.link.evil/open/",
                "https://user@verdeai.link/open/", "https://verdeai.link:8443/open/", "https://verdeai.link/opens/", "https://verdeai.link/")) {
            assertNull(bad, verdeLinkSlug(Uri.parse(bad + "k7m2q9xw4t")))
        }
    }

    @Test fun manifestMatchesPairAndLinkRoutes() {
        val app = RuntimeEnvironment.getApplication()
        fun matches(route: String): Boolean {
            val intent = Intent(Intent.ACTION_VIEW, Uri.parse(route)).addCategory(Intent.CATEGORY_BROWSABLE)
                .setPackage(app.packageName)
            return app.packageManager.queryIntentActivities(intent, 0).any { it.activityInfo.name == MainActivity::class.java.name }
        }
        assertTrue(matches("verde://pair"))
        assertTrue(matches("verde://links/open?slug=k7m2q9xw4t"))
        assertTrue(matches("verde://signin?runtime_id=${"a".repeat(32)}&request_id=${"b".repeat(32)}"))
        assertFalse(matches("verde://other/open"))
        assertTrue(matches("https://verdeai.dev/pair"))
        assertFalse(matches("http://verdeai.dev/pair"))
        assertFalse(matches("https://other.invalid/pair"))
        assertFalse(matches("https://verdeai.dev/other"))
        assertTrue(matches("https://verdeai.link/open/k7m2q9xw4t"))
        assertFalse(matches("https://verdeai.link/report"))
        assertFalse(matches("http://verdeai.link/open/k7m2q9xw4t"))
        assertFalse(matches("https://k7m2q9xw4t.verdeai.link/open/k7m2q9xw4t"))
    }
}

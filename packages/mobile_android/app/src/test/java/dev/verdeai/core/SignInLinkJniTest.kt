package dev.verdeai.core

import dev.verdeai.app.JniSignInLinks
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

/** The strict sign-in link rules through the real native `client_core` (plain JUnit, like [MentionsJniTest]). */
class SignInLinkJniTest {
    private val runtime = "a1".repeat(16)
    private val request = "b2".repeat(16)
    private val hosts = listOf(SignInLinkHost("other", "c3".repeat(16)), SignInLinkHost("desk", runtime), SignInLinkHost("new", null))

    private fun resolve(link: String) = runBlocking { JniSignInLinks.resolve(SignInLinkRequest(link = link, hosts = hosts)) }

    @Test fun aGoodLinkNamesThePairedComputerAndTheRequest() {
        val link = resolve("verde://signin?runtime_id=$runtime&request_id=$request")
        assertEquals("ok", link?.status)
        assertEquals("desk", link?.host_id)
        assertEquals(request, link?.request_id)
    }

    @Test fun anotherComputerAndBrokenLinksNameNothing() {
        val unknown = resolve("verde://signin?runtime_id=${"d4".repeat(16)}&request_id=$request")
        assertEquals("unknown_host", unknown?.status)
        assertNull(unknown?.host_id)
        for (bad in listOf("verde://signin", "verde://signin?runtime_id=$runtime", "verde://signin?runtime_id=$runtime&request_id=$request&allow=1",
                "verde://signin?runtime_id=${runtime.uppercase()}&request_id=$request", "verde://signin/?runtime_id=$runtime&request_id=$request",
                "verde://pair?runtime_id=$runtime&request_id=$request", "verde://signin?runtime_id=$runtime&request_id=$request#x")) {
            assertEquals(bad, "invalid", resolve(bad)?.status)
        }
    }
}

package dev.devfrs.supabase_realtime_push

import java.util.Base64
import kotlin.test.Test
import kotlin.test.assertFalse
import kotlin.test.assertTrue

internal class SecretKeyTest {
    // Joined at run time: a JWT literal in the repo trips the secret scanner.
    private fun jwt(role: String) = listOf("""{"alg":"HS256"}""", """{"role":"$role"}""")
        .joinToString(".", postfix = ".signature") { Base64.getUrlEncoder().withoutPadding().encodeToString(it.toByteArray()) }

    @Test
    fun aSecretOrServiceRoleKeyIsRefused() {
        assertTrue(isSecretKey("sb_secret_abc"))
        assertTrue(isSecretKey(jwt("service_role")))
    }

    @Test
    fun aPublishableKeyAnAnonJwtOrAKeyThatDoesNotParsePasses() {
        assertFalse(isSecretKey("sb_publishable_abc"))
        assertFalse(isSecretKey(jwt("anon")))
        assertFalse(isSecretKey("eyJ.not.json"))
    }
}

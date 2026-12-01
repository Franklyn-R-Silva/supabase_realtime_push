package dev.devfrs.supabase_realtime_push

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

internal class CleartextTest {
    private val refused = { _: String -> false }

    @Test
    fun anHttpUrlToARefusedHostIsBlocked() {
        assertEquals("10.0.2.2", blockedCleartextHost("http://10.0.2.2:54321", refused))
    }

    @Test
    fun httpsOrAnAllowedHostPasses() {
        assertNull(blockedCleartextHost("https://xyz.supabase.co", refused))
        assertNull(blockedCleartextHost("http://10.0.2.2:54321") { it == "10.0.2.2" })
    }

    @Test
    fun httpOutsideLocalDevelopmentNeedsAllowCleartext() {
        assertEquals("192.168.1.10", insecureCleartextHost("http://192.168.1.10", allowCleartext = false))
        assertNull(insecureCleartextHost("http://192.168.1.10", allowCleartext = true))
        assertNull(insecureCleartextHost("http://10.0.2.2:54321", allowCleartext = false))
        assertNull(insecureCleartextHost("http://[::1]:54321", allowCleartext = false))
        assertNull(insecureCleartextHost("https://xyz.supabase.co", allowCleartext = false))
    }
}

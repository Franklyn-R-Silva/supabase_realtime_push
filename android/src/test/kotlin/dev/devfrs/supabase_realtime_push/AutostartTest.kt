package dev.devfrs.supabase_realtime_push

import android.content.ActivityNotFoundException
import android.content.ComponentName
import android.content.ContextWrapper
import android.content.Intent
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import kotlin.test.assertEquals
import kotlin.test.fail

/** `openAutostartSettings` on a phone that has some of the makers' screens. */
@RunWith(RobolectricTestRunner::class)
internal class AutostartTest {
    private val tried = mutableListOf<ComponentName?>()

    /** Its answer on a phone where [opens] start, [refused] are not exported, and the rest are missing. */
    private fun open(opens: Set<ComponentName>, refused: Set<ComponentName> = emptySet()): Any? {
        val phone = object : ContextWrapper(RuntimeEnvironment.getApplication()) {
            override fun startActivity(intent: Intent) {
                tried += intent.component
                when (intent.component) {
                    in refused -> throw SecurityException("not exported")
                    !in opens -> throw ActivityNotFoundException()
                }
            }
        }
        var answer: Any? = null
        SupabaseRealtimePushPlugin().also { it.context = phone }.onMethodCall(
            MethodCall("openAutostartSettings", null),
            object : MethodChannel.Result {
                override fun success(result: Any?) {
                    answer = result
                }

                override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                    fail(errorCode)
                }

                override fun notImplemented() {
                    fail("openAutostartSettings not implemented")
                }
            },
        )
        return answer
    }

    @Test
    fun theFirstScreenThatStartsWins() {
        val (refused, missing, first, second) = AUTOSTART_SETTINGS

        assertEquals(true, open(opens = setOf(first, second), refused = setOf(refused)))
        assertEquals(listOf<ComponentName?>(refused, missing, first), tried)
    }

    @Test
    fun falseWhenNoneStarts() {
        assertEquals(false, open(opens = emptySet(), refused = setOf(AUTOSTART_SETTINGS.first())))
        assertEquals<List<ComponentName?>>(AUTOSTART_SETTINGS, tried)
    }
}

package dev.devfrs.supabase_realtime_push

import android.app.Activity
import org.junit.After
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import kotlin.test.assertEquals
import kotlin.test.assertNull

@RunWith(RobolectricTestRunner::class)
internal class FocusTest {
    @After
    fun clear() {
        Focus.id = null
    }

    @Test
    fun theFocusCountsOnlyWhileAnActivityIsStarted() {
        Focus.follow(RuntimeEnvironment.getApplication())
        Focus.id = "chat"
        assertNull(Focus.current())

        val activity = Robolectric.buildActivity(Activity::class.java).create().start()
        assertEquals("chat", Focus.current())

        activity.stop()
        assertNull(Focus.current())
    }
}

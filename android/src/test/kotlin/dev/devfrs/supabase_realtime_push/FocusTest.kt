package dev.devfrs.supabase_realtime_push

import android.app.Activity
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.junit.After
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import kotlin.test.assertEquals
import kotlin.test.assertNull
import kotlin.test.fail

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

    private fun plugin() = SupabaseRealtimePushPlugin().also { it.context = RuntimeEnvironment.getApplication() }

    private fun SupabaseRealtimePushPlugin.call(method: String, arguments: Any?) = onMethodCall(
        MethodCall(method, arguments),
        object : MethodChannel.Result {
            override fun success(result: Any?) = Unit

            override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) = fail(errorCode)

            override fun notImplemented() = fail("$method not implemented")
        },
    )

    /** The plugin reads nothing from the binding. */
    private fun SupabaseRealtimePushPlugin.engineGone() {
        val engine = FlutterPlugin.FlutterPluginBinding::class.java.constructors.single().newInstance(RuntimeEnvironment.getApplication(), null, null, null, null, null, null)
        onDetachedFromEngine(engine as FlutterPlugin.FlutterPluginBinding)
    }

    @Test
    fun aFocusGoesWithTheEngineThatSetItAndWithASignOut() {
        val app = plugin()
        app.call("setFocus", mapOf("id" to "chat"))

        // The background engine's plugin set none: the app's focus stays.
        plugin().engineGone()
        assertEquals("chat", Focus.id)
        // Swiped from recents: Dart never cleared it.
        app.engineGone()
        assertNull(Focus.id)

        app.call("setFocus", mapOf("id" to "chat"))
        app.call("stop", mapOf("forgetDevice" to true))
        assertNull(Focus.id)
    }
}

package dev.devfrs.supabase_realtime_push

import android.app.Activity
import android.os.Looper
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.junit.After
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue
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

    @Test
    fun anActivityStartedBeforeFollowDoesNotUncountTheOneOnScreen() {
        // A native splash, started before the engine attaches, opens the Flutter activity and stops.
        val splash = Robolectric.buildActivity(Activity::class.java).create().start()
        Focus.follow(RuntimeEnvironment.getApplication())
        val flutter = Robolectric.buildActivity(Activity::class.java).create().start()

        splash.stop()
        assertTrue(Focus.onScreen)

        flutter.stop()
        assertFalse(Focus.onScreen)
    }

    /** Whether the app leaving the screen, started with [config], has the service read the snapshot at once. */
    private fun readsOnLeavingTheScreen(config: Config): Boolean {
        val app = RuntimeEnvironment.getApplication()
        Store(app).run {
            credentialsOrCreate()
            this.config = config
            status = Store.RUNNING
        }
        Focus.follow(app)
        Robolectric.buildActivity(Activity::class.java).create().start().stop()
        shadowOf(Looper.getMainLooper()).idle()
        return shadowOf(app).nextStartedService?.action == RealtimePushService.ACTION_WATCH
    }

    @Test
    fun withSilentOnScreenLeavingTheScreenReadsTheSnapshotAtOnce() {
        val config = Config("https://x.supabase.co", "key", "snap", null, null, null, null)
        // What arrived on screen would otherwise wait for the next signal or watch.
        assertTrue(readsOnLeavingTheScreen(config.copy(silentOnScreen = true)))
        assertFalse(readsOnLeavingTheScreen(config))
    }

    @Test
    fun withForegroundServiceOffComingBackToTheScreenStartsTheService() {
        val app = RuntimeEnvironment.getApplication()
        fun starts(foregroundService: Boolean, status: String): Boolean {
            Store(app).run {
                credentialsOrCreate()
                config = Config("https://x.supabase.co", "key", "snap", null, null, null, null, foregroundService = foregroundService)
                this.status = status
            }
            Focus.follow(app)
            // The engine, attached at the launch, is not attached again.
            Robolectric.buildActivity(Activity::class.java).create().start().stop()
            return shadowOf(app).nextStartedService?.component?.className == RealtimePushService::class.java.name
        }

        assertTrue(starts(foregroundService = false, Store.RUNNING))
        assertFalse(starts(foregroundService = false, Store.STOPPED))
        // It never stopped.
        assertFalse(starts(foregroundService = true, Store.RUNNING))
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

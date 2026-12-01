package dev.devfrs.supabase_realtime_push

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.os.Bundle
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import java.lang.reflect.Proxy
import kotlin.test.assertEquals
import kotlin.test.assertNull
import kotlin.test.fail

/** Which notification tap `launchTap()` hands to Dart, across the activity lifecycle. */
@RunWith(RobolectricTestRunner::class)
internal class TapTest {
    private val context: Context = RuntimeEnvironment.getApplication()
    private val tap = mapOf("id" to "chat", "data" to """{"route":"/chat"}""")

    private fun plugin() = SupabaseRealtimePushPlugin().also { it.context = context }

    /** A fresh copy each time, as Android hands one to every activity it creates: key included. */
    private fun tapIntent() = Intent(context, Activity::class.java)
        .setAction(Shade.ACTION_TAP)
        .putExtra(Shade.EXTRA_KEY, Store(context).tapKey())
        .putExtra(Shade.EXTRA_ID, tap["id"])
        .putExtra(Shade.EXTRA_REVISION, 1L)
        .putExtra(Shade.EXTRA_DATA, tap["data"])

    /** The plugin only reads the activity from its binding. */
    private fun binding(intent: Intent): ActivityPluginBinding {
        val activity = Robolectric.buildActivity(Activity::class.java, intent).get()
        return Proxy.newProxyInstance(ActivityPluginBinding::class.java.classLoader, arrayOf(ActivityPluginBinding::class.java)) { _, method, _ ->
            if (method.name == "getActivity") activity else null
        } as ActivityPluginBinding
    }

    private fun SupabaseRealtimePushPlugin.launchTap(): Any? {
        var handed: Any? = null
        onMethodCall(
            MethodCall("launchTap", null),
            object : MethodChannel.Result {
                override fun success(result: Any?) {
                    handed = result
                }

                override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                    fail(errorCode)
                }

                override fun notImplemented() {
                    fail("launchTap not implemented")
                }
            },
        )
        return handed
    }

    @Test
    fun aTapThatStartedTheAppIsHandedOnce() {
        val plugin = plugin()
        plugin.onAttachedToActivity(binding(tapIntent()))

        assertEquals(tap, plugin.launchTap())
        assertNull(plugin.launchTap())
    }

    @Test
    fun afterTheProcessDiedTheRecreatedActivityDoesNotHandTheOldTapAgain() {
        // What the activity saved before Android killed the process.
        val saved = Bundle().also(plugin()::onSaveInstanceState)

        val plugin = plugin()
        plugin.onAttachedToActivity(binding(tapIntent()))
        plugin.onRestoreInstanceState(saved)

        assertNull(plugin.launchTap())
    }

    @Test
    fun aConfigurationChangeKeepsATapDartHasNotReadYet() {
        val plugin = plugin()
        plugin.onAttachedToActivity(binding(tapIntent()))
        val saved = Bundle().also(plugin::onSaveInstanceState)

        plugin.onDetachedFromActivityForConfigChanges()
        plugin.onReattachedToActivityForConfigChanges(binding(tapIntent()))
        plugin.onRestoreInstanceState(saved)

        assertEquals(tap, plugin.launchTap())
    }

    @Test
    fun reopenedFromRecentsIsNotATap() {
        val plugin = plugin()
        plugin.onAttachedToActivity(binding(tapIntent().addFlags(Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY)))

        assertNull(plugin.launchTap())
    }
}

package dev.devfrs.supabase_realtime_push

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.os.Bundle
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import java.lang.reflect.Proxy
import java.nio.ByteBuffer
import kotlin.test.assertEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue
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

    private fun SupabaseRealtimePushPlugin.stop(forgetDevice: Boolean) = onMethodCall(
        MethodCall("stop", mapOf("forgetDevice" to forgetDevice)),
        object : MethodChannel.Result {
            override fun success(result: Any?) = Unit

            override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                fail(errorCode)
            }

            override fun notImplemented() {
                fail("stop not implemented")
            }
        },
    )

    @Test
    fun signingOutForgetsATapDartHasNotRead() {
        val plugin = plugin()
        plugin.onAttachedToActivity(binding(tapIntent()))

        plugin.stop(forgetDevice = true)

        assertNull(plugin.launchTap())
    }

    /** Keeps each reply Dart owes, as the engine does while Dart has not answered yet. */
    private class PendingReplies : BinaryMessenger {
        val replies = mutableListOf<BinaryMessenger.BinaryReply>()

        override fun send(channel: String, message: ByteBuffer?) = Unit

        override fun send(channel: String, message: ByteBuffer?, callback: BinaryMessenger.BinaryReply?) {
            replies += callback!!
        }

        override fun setMessageHandler(channel: String, handler: BinaryMessenger.BinaryMessageHandler?) = Unit
    }

    @Test
    fun aTapFromBeforeASignOutIsNoTapForTheNextUser() {
        Store(context).credentialsOrCreate()
        // A copy that outlived its notification, on a watch say.
        val old = tapIntent()
        val plugin = plugin()
        plugin.stop(forgetDevice = true)
        Store(context).credentialsOrCreate()

        plugin.onAttachedToActivity(binding(old))

        assertNull(plugin.launchTap())
    }

    @Test
    fun aTapDartRefusesOnlyAfterSignOutIsNotKept() {
        Store(context).credentialsOrCreate()
        val dart = PendingReplies()
        val plugin = plugin().also { it.channel = MethodChannel(dart, "supabase_realtime_push") }
        plugin.onNewIntent(tapIntent())

        // Flutter held the tap until the app's first call, the sign-out; nothing listens to taps then.
        plugin.stop(forgetDevice = true)
        dart.replies.single().reply(StandardMethodCodec.INSTANCE.encodeErrorEnvelope("no_listener", null, null).apply { rewind() })

        assertNull(plugin.launchTap())
    }

    @Test
    fun aTapThatArrivesAfterSignOutIsNotKept() {
        // stop(forgetDevice: true) ran between the user's tap and onNewIntent: no pair, before or after.
        val dart = PendingReplies()
        val plugin = plugin().also { it.channel = MethodChannel(dart, "supabase_realtime_push") }
        plugin.onNewIntent(tapIntent())

        dart.replies.single().reply(StandardMethodCodec.INSTANCE.encodeErrorEnvelope("no_listener", null, null).apply { rewind() })

        assertNull(plugin.launchTap())
    }

    @Test
    fun aTapDartRefusesIsTheNextLaunchTap() {
        Store(context).credentialsOrCreate()
        val dart = PendingReplies()
        val plugin = plugin().also { it.channel = MethodChannel(dart, "supabase_realtime_push") }
        plugin.onNewIntent(tapIntent())

        dart.replies.single().reply(StandardMethodCodec.INSTANCE.encodeErrorEnvelope("no_listener", null, null).apply { rewind() })

        assertEquals(tap, plugin.launchTap())
    }

    @Test
    fun aTapThatOpensAnActivityOnACachedEngineGoesToDartNotToLaunchTap() {
        Store(context).credentialsOrCreate()
        val dart = PendingReplies()
        val plugin = plugin().also { it.channel = MethodChannel(dart, "supabase_realtime_push") }
        plugin.onAttachedToActivity(binding(Intent()))
        plugin.onRestoreInstanceState(null)
        assertNull(plugin.launchTap())
        plugin.onDetachedFromActivity()

        plugin.onAttachedToActivity(binding(tapIntent()))
        plugin.onRestoreInstanceState(null)

        assertEquals(1, dart.replies.size)
        assertNull(plugin.launchTap())
        // Nothing listens to taps: kept, as any other.
        dart.replies.single().reply(StandardMethodCodec.INSTANCE.encodeErrorEnvelope("no_listener", null, null).apply { rewind() })
        assertEquals(tap, plugin.launchTap())
    }

    @Test
    fun anActivityRecreatedOnACachedEngineDoesNotSendTheOldTapAgain() {
        Store(context).credentialsOrCreate()
        val dart = PendingReplies()
        val plugin = plugin().also { it.channel = MethodChannel(dart, "supabase_realtime_push") }
        plugin.onAttachedToActivity(binding(tapIntent()))
        plugin.onRestoreInstanceState(null)
        assertEquals(tap, plugin.launchTap())
        // Android destroyed the activity alone, to free memory.
        val saved = Bundle().also(plugin::onSaveInstanceState)
        plugin.onDetachedFromActivity()

        plugin.onAttachedToActivity(binding(tapIntent()))
        plugin.onRestoreInstanceState(saved)

        assertTrue(dart.replies.isEmpty())
        assertNull(plugin.launchTap())
    }

    @Test
    fun reopenedFromRecentsIsNotATap() {
        val plugin = plugin()
        plugin.onAttachedToActivity(binding(tapIntent().addFlags(Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY)))

        assertNull(plugin.launchTap())
    }
}

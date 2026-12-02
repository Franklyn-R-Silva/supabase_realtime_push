package dev.devfrs.supabase_realtime_push

import android.app.Activity
import android.content.Context
import android.content.pm.PackageManager
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import java.lang.reflect.Proxy
import kotlin.test.assertEquals
import kotlin.test.assertTrue
import kotlin.test.fail

/** What `requestNotificationPermission` answers while the system dialog shows (Android 13+). */
@RunWith(RobolectricTestRunner::class)
internal class PermissionTest {
    private val context: Context = RuntimeEnvironment.getApplication()

    @Test
    fun aSecondRequestWhileTheDialogShowsGetsTheSameAnswer() {
        val activity = Robolectric.buildActivity(Activity::class.java).get()
        // The plugin only reads the activity from its binding.
        val binding = Proxy.newProxyInstance(ActivityPluginBinding::class.java.classLoader, arrayOf(ActivityPluginBinding::class.java)) { _, method, _ ->
            if (method.name == "getActivity") activity else null
        } as ActivityPluginBinding
        val plugin = SupabaseRealtimePushPlugin().also { it.context = context }
        plugin.onAttachedToActivity(binding)
        val answers = mutableListOf<Any?>()

        // A double tap on the button that asks.
        repeat(2) {
            plugin.onMethodCall(
                MethodCall("requestNotificationPermission", null),
                object : MethodChannel.Result {
                    override fun success(result: Any?) {
                        answers += result
                    }

                    override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                        fail(errorCode)
                    }

                    override fun notImplemented() {
                        fail("requestNotificationPermission not implemented")
                    }
                },
            )
        }
        assertTrue(answers.isEmpty())
        val dialog = shadowOf(activity).lastRequestedPermission
        plugin.onRequestPermissionsResult(dialog.requestCode, dialog.requestedPermissions, intArrayOf(PackageManager.PERMISSION_GRANTED))

        assertEquals(listOf<Any?>(true, true), answers)
    }
}

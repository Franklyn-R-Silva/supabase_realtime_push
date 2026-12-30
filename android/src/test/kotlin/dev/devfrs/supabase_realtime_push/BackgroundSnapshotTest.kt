package dev.devfrs.supabase_realtime_push

import android.app.Activity
import android.content.Context
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.After
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.shadows.ShadowPowerManager
import java.lang.reflect.Proxy
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlin.test.fail

/** When the service hands a snapshot to the app's `onBackgroundSnapshot` handler, and for how long it waits. */
@RunWith(RobolectricTestRunner::class)
internal class BackgroundSnapshotTest {
    private val context: Context = RuntimeEnvironment.getApplication()
    private val plugin = SupabaseRealtimePushPlugin().also { it.context = context }
    private val send = BackgroundSnapshot.send

    /** What reached the engine: the handler's handle and the snapshot. Each answered at once. */
    private val sent = mutableListOf<Pair<Long, Map<String, Any?>>>()

    @Before
    fun setUp() {
        // Other tests attach plugins to activities and leave them.
        BackgroundSnapshot.activities.clear()
        BackgroundSnapshot.send = { _, _, handler, snapshot, done ->
            sent += handler to snapshot
            done()
        }
        val store = Store(context)
        store.credentialsOrCreate()
        store.config = Config("http://127.0.0.1:9", "key", "snap", null, null, null, null, foregroundService = false)
        store.status = Store.RUNNING
    }

    @After
    fun tearDown() {
        BackgroundSnapshot.send = send
        BackgroundSnapshot.activities.clear()
    }

    /** [onCall] sees each request's path before its answer. */
    private fun read(onCall: (String) -> Unit = {}) = RealtimePushService.readWithoutService(
        context,
        OkHttpClient.Builder().addInterceptor { chain ->
            onCall(chain.request().url.encodedPath)
            Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1).code(200).message("")
                .body("""{"badge":2,"notifications":[]}""".toResponseBody()).build()
        }.build(),
    )

    private fun register(arguments: Map<String, Any?> = mapOf("dispatcher" to 7L, "handler" to 9)) = plugin.onMethodCall(
        MethodCall("onBackgroundSnapshot", arguments),
        object : MethodChannel.Result {
            override fun success(result: Any?) = Unit

            override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) = fail(errorCode)

            override fun notImplemented() = fail("onBackgroundSnapshot not implemented")
        },
    )

    /** The plugin only reads the activity from its binding. */
    private fun binding(): ActivityPluginBinding {
        val activity = Robolectric.buildActivity(Activity::class.java).get()
        return Proxy.newProxyInstance(ActivityPluginBinding::class.java.classLoader, arrayOf(ActivityPluginBinding::class.java)) { _, method, _ ->
            if (method.name == "getActivity") activity else null
        } as ActivityPluginBinding
    }

    @Test
    fun withoutAHandlerNoEngineStarts() {
        read()
        assertTrue(sent.isEmpty())
    }

    @Test
    fun aRegisteredHandlerGetsEachSnapshotWhileNoActivityIsAttached() {
        register()
        read()
        assertEquals(listOf(9L to mapOf<String, Any?>("badge" to 2, "notifications" to emptyList<Any?>())), sent)
    }

    @Test
    fun aNullHandlerTurnsItOff() {
        register()
        register(mapOf("handler" to null))
        assertNull(Store(context).backgroundHandles())
        read()
        assertTrue(sent.isEmpty())
    }

    @Test
    fun whileAnActivityIsAttachedTheAppGetsItOnSnapshotsInstead() {
        register()
        plugin.onAttachedToActivity(binding())
        read()
        assertTrue(sent.isEmpty())

        plugin.onDetachedFromActivity()
        read()
        assertEquals(1, sent.size)
    }

    @Test
    fun duringAConfigurationChangeTheAppIsStillOnScreenUntilItsEngineGoes() {
        register()
        plugin.onAttachedToActivity(binding())
        plugin.onDetachedFromActivityForConfigChanges()
        read()
        assertTrue(sent.isEmpty())

        // A FlutterActivity's own engine goes with the activity it was detached from, without onDetachedFromActivity.
        // The plugin reads nothing from the binding.
        val engine = FlutterPlugin.FlutterPluginBinding::class.java.constructors.single().newInstance(context, null, null, null, null, null, null)
        plugin.onDetachedFromEngine(engine as FlutterPlugin.FlutterPluginBinding)
        read()
        assertEquals(1, sent.size)
    }

    @Test
    fun aStopDuringTheReportHandsTheOldSnapshotToNoHandler() {
        register()
        read { if (it.endsWith(REPORT_FUNCTION)) Store(context).status = Store.STOPPED }
        assertTrue(sent.isEmpty())
    }

    @Test
    fun aNewerReadAppliedDuringTheReportIsTheLastTheHandlerGets() {
        register()
        read { if (it.endsWith(REPORT_FUNCTION)) read() }
        assertEquals(1, sent.size)
    }

    @Test
    fun aHandlerThatDoesNotReturnIsLeftAfterTheLimit() {
        register()
        BackgroundSnapshot.send = { _, _, _, _, _ -> }

        val started = System.nanoTime()
        BackgroundSnapshot.run(context, emptyMap(), limitMs = 200)
        val waitedMs = (System.nanoTime() - started) / 1_000_000

        assertTrue(waitedMs in 200..5_000, "waited $waitedMs ms")
        assertFalse(ShadowPowerManager.getLatestWakeLock().isHeld)
    }
}

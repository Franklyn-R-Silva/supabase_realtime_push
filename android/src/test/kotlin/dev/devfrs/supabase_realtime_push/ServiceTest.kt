package dev.devfrs.supabase_realtime_push

import android.app.AlarmManager
import android.app.ForegroundServiceStartNotAllowedException
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.net.ConnectivityManager
import android.os.BatteryManager
import android.os.Build
import android.os.HandlerThread
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.provider.Settings
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import okio.Buffer
import org.json.JSONObject
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.shadows.ShadowLog
import org.robolectric.shadows.ShadowLooper
import org.robolectric.shadows.ShadowPowerManager
import org.robolectric.shadows.ShadowSystemClock
import org.robolectric.util.ReflectionHelpers
import java.net.InetAddress
import java.net.ServerSocket
import java.time.Duration
import java.util.Locale
import java.util.TimeZone
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlin.test.fail

@RunWith(RobolectricTestRunner::class)
internal class ServiceTest {
    private val context: Context = RuntimeEnvironment.getApplication()
    private val store = Store(context)
    private val alarms = shadowOf(context.getSystemService(AlarmManager::class.java))
    private val manager = context.getSystemService(NotificationManager::class.java)

    // A closed port: the socket fails at once, nothing leaves the machine.
    private fun running(foregroundService: Boolean) {
        store.credentialsOrCreate()
        store.config = Config("http://127.0.0.1:9", "key", "snap", "Messages", "Connected", "Waiting", null, foregroundService = foregroundService)
        store.status = Store.RUNNING
    }

    private fun exempt() = shadowOf(context.getSystemService(PowerManager::class.java)).setIgnoringBatteryOptimizations(context.packageName, true)

    /** Starts the service and returns whether it went foreground, destroying it after. */
    private fun startsForeground(): Boolean {
        val controller = Robolectric.buildService(RealtimePushService::class.java, Intent()).create().startCommand(0, 1)
        val shadow = shadowOf(controller.get())
        try {
            assertFalse(shadow.isStoppedBySelf)
            return shadow.lastForegroundNotification != null
        } finally {
            controller.destroy()
        }
    }

    /** Answers the snapshot call with [body], without a network. */
    private fun snapshot(body: String, code: Int = 200) = OkHttpClient.Builder().addInterceptor { chain ->
        Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1).code(code).message("")
            .body(body.toResponseBody()).build()
    }.build()

    @Test
    fun aRebootAQuickBootOrAnUpdateStartsTheServiceAndNothingElseDoes() {
        running(foregroundService = false)
        val app = shadowOf(RuntimeEnvironment.getApplication())
        fun starts(action: String): Boolean {
            BootReceiver().onReceive(context, Intent(action))
            return app.nextStartedService?.component?.className == RealtimePushService::class.java.name
        }

        for (action in BootReceiver.ACTIONS) {
            assertTrue(starts(action), action)
            // The manifest's filter lists it too, or Android never delivers it.
            val receivers = context.packageManager.queryBroadcastReceivers(Intent(action).setPackage(context.packageName), 0)
            assertTrue(receivers.any { it.activityInfo.name == BootReceiver::class.java.name }, action)
        }
        assertFalse(starts(Intent.ACTION_SCREEN_ON))
        store.status = Store.STOPPED
        assertFalse(starts(Intent.ACTION_BOOT_COMPLETED))
    }

    @Test
    fun notExemptItRunsInTheForegroundWithTheConnectedNotification() {
        running(foregroundService = true)
        assertTrue(startsForeground())
    }

    @Test
    fun withForegroundServiceOffItNeverGoesForeground() {
        running(foregroundService = false)
        assertFalse(startsForeground())
    }

    @Test
    fun exemptItNeverGoesForeground() {
        running(foregroundService = true)
        exempt()
        assertFalse(startsForeground())
    }

    @Test
    fun refusedTheForegroundItStaysStartedUntilTheWatchReadEnds() {
        running(foregroundService = true)
        val controller = Robolectric.buildService(RealtimePushService::class.java, Intent()).create()
        val shadow = shadowOf(controller.get())
        shadow.setThrowInStartForeground(ForegroundServiceStartNotAllowedException("from the background"))
        try {
            // A server that never answers holds the read until it closes.
            ServerSocket(0, 1, InetAddress.getByName("127.0.0.1")).use { server ->
                server.soTimeout = 10_000
                store.config = store.config!!.copy(supabaseUrl = "http://127.0.0.1:${server.localPort}")
                controller.startCommand(0, 7)
                server.accept().use {
                    assertFalse(shadow.isStoppedBySelf)
                    assertEquals("foreground not allowed from the background: waiting for the app to open", store.lastError()?.reason)
                }
            }
            Thread.getAllStackTraces().keys.filter { it.name == "supabase-realtime-push-watch" }.forEach { it.join(5_000) }
            // This start only: a later one would keep the service.
            assertEquals(7, shadow.stopSelfId)
        } finally {
            controller.destroy()
        }
    }

    @Test
    fun theWatchWithoutTheServiceShowsTheSnapshotAndSetsTheNextOne() {
        running(foregroundService = false)

        RealtimePushService.readWithoutService(context, snapshot("""{"notifications":[{"id":"a","revision":1,"title":"Hi"}]}"""))

        assertEquals(listOf("a"), manager.activeNotifications.map { it.tag })
        assertNotNull(alarms.peekNextScheduledAlarm())
    }

    @Test
    fun aSnapshotReadBeforeOneAlreadyAppliedIsDropped() {
        running(foregroundService = false)
        // The service reads and applies a newer snapshot while the watch's read is in flight.
        val slow = OkHttpClient.Builder().addInterceptor { chain ->
            RealtimePushService.readWithoutService(context, snapshot("""{"badge":2,"notifications":[{"id":"new","revision":1,"title":"Hi"}]}"""))
            Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1).code(200).message("")
                .body("""{"badge":1,"notifications":[{"id":"read","revision":1,"title":"Hi"}]}""".toResponseBody()).build()
        }.build()

        RealtimePushService.readWithoutService(context, slow)

        assertEquals(listOf("new"), manager.activeNotifications.map { it.tag })
        assertEquals(2, LastSnapshot.get()!!["badge"])
        // Dropped, but tool/measure still counts what it moved.
        assertEquals(2, ShadowLog.getLogsForTag(TAG).count { it.msg.startsWith("bytes snapshot") })
    }

    @Test
    fun theWatchWithoutTheServiceStopsForARejectedPair() {
        running(foregroundService = false)

        RealtimePushService.readWithoutService(context, snapshot("null"))

        assertEquals(Store.REJECTED, store.status)
        assertNull(alarms.peekNextScheduledAlarm())
    }

    @Test
    fun aStopWhileTheSnapshotIsInFlightStaysStoppedWhenTheAnswerIsNull() {
        running(foregroundService = false)
        val plugin = SupabaseRealtimePushPlugin().also { it.context = context }
        // The user turns it off while the read is in flight, and the server has just deleted the device.
        val stoppedMeanwhile = OkHttpClient.Builder().addInterceptor { chain ->
            plugin.call("stop", mapOf("forgetDevice" to false))
            Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1).code(200).message("")
                .body("null".toResponseBody()).build()
        }.build()

        RealtimePushService.readWithoutService(context, stoppedMeanwhile)

        // Rejected, the app would register and start again, undoing the user's stop.
        assertEquals(Store.STOPPED, store.status)
    }

    @Test
    fun aRejectedPairForgetsWhatTheShadeRemembered() {
        running(foregroundService = false)
        RealtimePushService.readWithoutService(context, snapshot("""{"notifications":[{"id":"a","revision":1,"title":"Hi"}]}"""))
        store.saveError("snapshot failed: HTTP 500")
        val error = store.lastError()

        RealtimePushService.readWithoutService(context, snapshot("null"))

        assertEquals(Memory(), store.memory())
        assertEquals(Store.REJECTED, store.status)
        assertEquals(error, store.lastError())
    }

    @Test
    fun anAnswerAboutAPairReplacedMeanwhileIsIgnored() {
        running(foregroundService = false)
        // Signed out and in as someone else while the read was in flight; the old pair is unknown now.
        val switching = OkHttpClient.Builder().addInterceptor { chain ->
            store.forgetDevice()
            store.credentialsOrCreate()
            store.status = Store.RUNNING
            Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1).code(200).message("")
                .body("null".toResponseBody()).build()
        }.build()

        RealtimePushService.readWithoutService(context, switching)

        assertEquals(Store.RUNNING, store.status)
    }

    @Test
    fun theWatchDoesNothingOnceStopped() {
        running(foregroundService = false)
        store.status = Store.STOPPED

        RealtimePushService.readWithoutService(context, snapshot("""{"notifications":[{"id":"a","revision":1,"title":"Hi"}]}"""))

        assertTrue(manager.activeNotifications.isEmpty())
        assertNull(alarms.peekNextScheduledAlarm())
    }

    /** What the plugin answers Dart's [method]. */
    private fun SupabaseRealtimePushPlugin.call(method: String, arguments: Any? = null): Any? {
        var answer: Any? = null
        onMethodCall(
            MethodCall(method, arguments),
            object : MethodChannel.Result {
                override fun success(result: Any?) {
                    answer = result
                }

                override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                    fail(errorCode)
                }

                override fun notImplemented() {
                    fail("$method not implemented")
                }
            },
        )
        return answer
    }

    @Test
    fun anAppliedSnapshotGoesToDartAFailedOneDoesNot() {
        running(foregroundService = false)
        val handed = mutableListOf<Map<String, Any?>>()
        val listener: (Map<String, Any?>) -> Unit = { handed += it }
        LastSnapshot.listen(listener)
        try {
            RealtimePushService.readWithoutService(
                context,
                snapshot("""{"badge":3,"notifications":[{"id":"a","revision":1,"title":"Hi","silent":true,"data":{"k":"v"}}]}"""),
            )
            RealtimePushService.readWithoutService(context, snapshot("""{"code":"PGRST202"}""", code = 404))
            shadowOf(Looper.getMainLooper()).idle()
        } finally {
            LastSnapshot.unlisten(listener)
        }

        val applied = mapOf(
            "badge" to 3,
            "notifications" to listOf(mapOf("id" to "a", "revision" to 1L, "title" to "Hi", "body" to null, "data" to """{"k":"v"}""", "silent" to true)),
        )
        assertEquals(listOf<Map<String, Any?>>(applied), handed)
        assertEquals(applied, SupabaseRealtimePushPlugin().also { it.context = context }.call("lastSnapshot"))
    }

    @Test
    fun aSnapshotStillOnItsWayToDartWhenTheAppStopsIsDropped() {
        running(foregroundService = false)
        val handed = mutableListOf<Map<String, Any?>>()
        val listener: (Map<String, Any?>) -> Unit = { handed += it }
        LastSnapshot.listen(listener)
        try {
            // Off the main thread, as the service does: its post waits behind the stop().
            val reader = Thread { LastSnapshot.applied(Snapshot(null, emptyList()), store, store.credentials()!!) }
            reader.start()
            reader.join()
            SupabaseRealtimePushPlugin().also { it.context = context }.call("stop", mapOf("forgetDevice" to true))
            shadowOf(Looper.getMainLooper()).idle()
        } finally {
            LastSnapshot.unlisten(listener)
        }
        assertTrue(handed.isEmpty())
    }

    @Test
    fun aFailedReadLeavesNoConnectionToReuse() {
        running(foregroundService = false)
        // A server that keeps the connection open after its answer, as one that died in the pool looks.
        ServerSocket(0, 1, InetAddress.getByName("127.0.0.1")).use { server ->
            store.config = store.config!!.copy(supabaseUrl = "http://127.0.0.1:${server.localPort}")
            Thread {
                val client = server.accept()
                client.getInputStream().read(ByteArray(8192))
                client.getOutputStream().write("HTTP/1.1 503 Down\r\nContent-Length: 0\r\n\r\n".toByteArray())
            }.start()
            val http = OkHttpClient()
            RealtimePushService.readWithoutService(context, http)
            assertEquals("snapshot failed: HTTP 503", store.lastError()?.reason)
            assertEquals(0, http.connectionPool.connectionCount())
        }
    }

    @Test
    fun onlyTheIdsSilentOnScreenKeptFromRingingAreMarkedForDart() {
        running(foregroundService = false)
        val snapshot = Snapshot(null, listOf(SnapshotNotification("a", 1, "A", null, false, null), SnapshotNotification("b", 1, "B", null, false, null)))

        val handed = mutableListOf<Map<String, Any?>>()
        val listener: (Map<String, Any?>) -> Unit = { handed += it }
        LastSnapshot.listen(listener)
        val map = try {
            LastSnapshot.applied(snapshot, store, store.credentials()!!, silenced = setOf("a")).also { shadowOf(Looper.getMainLooper()).idle() }
        } finally {
            LastSnapshot.unlisten(listener)
        }

        fun entries(map: Map<String, Any?>?) = (map!!["notifications"] as List<*>).map { it as Map<*, *> }
        for (sent in listOf(map, handed.single())) {
            val (a, b) = entries(sent)
            assertEquals(true, a["silencedOnScreen"])
            // Absent, not false: without onScreen: silent the key never appears.
            assertFalse("silencedOnScreen" in b)
        }
        // lastSnapshot() after a relaunch must not alert again for what already alerted.
        assertTrue(entries(LastSnapshot.get()).none { "silencedOnScreen" in it })
    }

    @Test
    fun aSnapshotOfAPairASignOutReplacedDuringItsPicturesGoesNowhere() {
        running(foregroundService = false)
        val plugin = SupabaseRealtimePushPlugin().also { it.context = context }
        val icon = "https://x/previous-user.png"
        // While the avatar downloads, the app signs the user out and starts the next one: running, a new pair.
        val http = OkHttpClient.Builder().addInterceptor { chain ->
            val picture = chain.request().url.toString() == icon
            if (picture) {
                plugin.call("stop", mapOf("forgetDevice" to true))
                store.credentialsOrCreate()
                store.status = Store.RUNNING
            }
            val body = if (picture) "a picture" else """{"notifications":[{"id":"a","revision":1,"title":"Hi","largeIcon":"$icon"}]}"""
            Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1).code(200).message("").body(body.toResponseBody()).build()
        }.build()

        RealtimePushService.readWithoutService(context, http)

        // Neither the shade nor Dart get the previous user's entries, and no report with their pair marks the next one's sent.
        assertTrue(manager.activeNotifications.isEmpty())
        assertNull(LastSnapshot.get())
        assertNull(store.reported)
    }

    @Test
    fun theLastSnapshotIsForgottenForARejectedPairAndOnStop() {
        running(foregroundService = false)
        val plugin = SupabaseRealtimePushPlugin().also { it.context = context }
        val one = """{"notifications":[{"id":"a","revision":1,"title":"Hi"}]}"""

        RealtimePushService.readWithoutService(context, snapshot(one))
        assertNotNull(plugin.call("lastSnapshot"))
        RealtimePushService.readWithoutService(context, snapshot("null"))
        assertNull(plugin.call("lastSnapshot"))

        store.status = Store.RUNNING
        RealtimePushService.readWithoutService(context, snapshot(one))
        plugin.call("stop", mapOf("forgetDevice" to false))
        assertNull(plugin.call("lastSnapshot"))
    }

    @Test
    fun aSavedKeyOkHttpCannotSendIsRejectedNotACrash() {
        running(foregroundService = false)
        // Saved by 0.1.0: Kotlin's trim keeps a BOM, which OkHttp refuses in a header. Rejected, the app starts again.
        store.config = store.config!!.copy(publishableKey = "﻿sb_publishable_x")

        RealtimePushService.readWithoutService(context, snapshot("""{"notifications":[]}"""))

        assertEquals(Store.REJECTED, store.status)
    }

    @Test
    fun aSavedUrlOrKeyOkHttpCannotSendStopsTheServiceRejected() {
        // Saved by 0.1.0, whose start checked neither. The socket takes the key in its URL, encoded, and only fails.
        val saved = listOf<(Config) -> Config>(
            { it.copy(supabaseUrl = "https://abc.supabase.co:70000") },
            { it.copy(publishableKey = "﻿sb_publishable_x") },
        )
        for (save in saved) {
            running(foregroundService = false)
            store.config = save(store.config!!)
            val threads = { Thread.getAllStackTraces().keys.filter { it.name == "supabase-realtime-push" }.toSet() }
            val before = threads()
            val controller = Robolectric.buildService(RealtimePushService::class.java, Intent()).create()
            val looper = shadowOf(((threads() - before).single() as HandlerThread).looper)
            try {
                controller.startCommand(0, 1)
                looper.idleUntil { shadowOf(controller.get()).isStoppedBySelf }

                assertEquals(Store.REJECTED, store.status)
            } finally {
                controller.destroy()
            }
        }
    }

    @Test
    fun startRefusesAUrlOkHttpCannotParse() {
        var code: String? = null
        SupabaseRealtimePushPlugin().also { it.context = context }.onMethodCall(
            MethodCall("start", mapOf("supabaseUrl" to "https://abc.supabase.co:70000", "publishableKey" to "key", "snapshotFunction" to "snap")),
            object : MethodChannel.Result {
                override fun success(result: Any?) {
                    fail("started")
                }

                override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                    code = errorCode
                }

                override fun notImplemented() {
                    fail("start not implemented")
                }
            },
        )

        assertEquals("bad_arguments", code)
        assertNull(store.config)
    }

    @Test
    fun startMarksAnUrgentChannel() {
        SupabaseRealtimePushPlugin().also { it.context = context }.call(
            "start",
            mapOf(
                "supabaseUrl" to "https://abc.supabase.co", "publishableKey" to "key", "snapshotFunction" to "snap",
                "channels" to mapOf("alarms" to "Alarms", "chat" to "Chat"), "channelImportance" to mapOf("alarms" to "urgent"),
            ),
        )

        assertEquals(mapOf("alarms" to NotificationManager.IMPORTANCE_MAX), store.config?.channelImportance)
    }

    @Test
    fun fullScreenNeedsTheAppToDeclareItEvenWhereAndroidAsksNothingMore() {
        val plugin = SupabaseRealtimePushPlugin().also { it.context = context }
        val sdk = Build.VERSION.SDK_INT
        // Android 9 lets any app open full screen.
        ReflectionHelpers.setStaticField(Build.VERSION::class.java, "SDK_INT", Build.VERSION_CODES.P)
        try {
            assertEquals(false, plugin.call("canUseFullScreenIntent"))
            val info = shadowOf(context.packageManager).getInternalMutablePackageInfo(context.packageName)
            info.requestedPermissions = arrayOf(*info.requestedPermissions.orEmpty(), android.Manifest.permission.USE_FULL_SCREEN_INTENT)
            assertEquals(true, plugin.call("canUseFullScreenIntent"))
        } finally {
            ReflectionHelpers.setStaticField(Build.VERSION::class.java, "SDK_INT", sdk)
        }
    }

    @Test
    fun openFullScreenIntentSettingsOpensItsOwnPage() {
        SupabaseRealtimePushPlugin().also { it.context = context }.call("openFullScreenIntentSettings")

        val opened = shadowOf(RuntimeEnvironment.getApplication()).nextStartedActivity
        assertEquals(Settings.ACTION_MANAGE_APP_USE_FULL_SCREEN_INTENT, opened.action)
        assertEquals("package:${context.packageName}", opened.dataString)
    }

    @Test
    fun aFailedSnapshotIsTheLastErrorUntilOneWorks() {
        running(foregroundService = false)

        RealtimePushService.readWithoutService(context, snapshot("""{"code":"PGRST202","message":"no such function"}""", code = 404))
        assertEquals("snapshot failed: HTTP 404 (PGRST202)", store.lastError()?.reason)

        RealtimePushService.readWithoutService(context, snapshot("""{"notifications":[]}"""))
        assertNull(store.lastError())
    }

    /** Answers the snapshot with one notification and the report with [code], keeping each report's `p_info`. */
    private fun reporting(reports: MutableList<JSONObject>, code: Int = 200) = OkHttpClient.Builder().addInterceptor { chain ->
        val request = chain.request()
        val report = request.url.encodedPath.endsWith("/$REPORT_FUNCTION")
        if (report) reports += JSONObject(Buffer().also { request.body!!.writeTo(it) }.readUtf8()).getJSONObject("p_info")
        val body = when {
            !report -> """{"notifications":[{"id":"a","revision":1,"title":"Hi"}]}"""
            code == 200 -> "true"
            else -> """{"code":"PGRST202"}"""
        }
        Response.Builder().request(request).protocol(Protocol.HTTP_1_1).code(if (report) code else 200).message("")
            .body(body.toResponseBody()).build()
    }.build()

    @Test
    fun theReportGoesOnceThenOnlyWhenSomethingInItChangedOrStartRan() {
        running(foregroundService = false)
        manager.createNotificationChannel(NotificationChannel("promotions", "Promotions", NotificationManager.IMPORTANCE_NONE))
        val reports = mutableListOf<JSONObject>()

        repeat(2) { RealtimePushService.readWithoutService(context, reporting(reports)) }

        assertEquals(1, reports.size)
        val info = reports[0]
        // appVersion is left out when the package has no versionName, as in these tests.
        assertTrue(info.keys().asSequence().all { it in setOf("exempt", "notifications", "mutedChannels", "foregroundService", "sdk", "appVersion", "locale", "timeZone") })
        assertFalse(info.getBoolean("exempt"))
        assertTrue(info.getBoolean("notifications"))
        assertEquals("""["promotions"]""", info.getJSONArray("mutedChannels").toString())
        assertFalse(info.getBoolean("foregroundService"))
        assertEquals(Build.VERSION.SDK_INT, info.getInt("sdk"))
        assertEquals(Locale.getDefault().toLanguageTag(), info.getString("locale"))
        assertEquals(TimeZone.getDefault().id, info.getString("timeZone"))

        exempt()
        RealtimePushService.readWithoutService(context, reporting(reports))
        assertEquals(2, reports.size)
        assertTrue(reports[1].getBoolean("exempt"))

        // The device row may be new (registered again after `rejected`): sent again, though nothing changed.
        SupabaseRealtimePushPlugin().also { it.context = context }.call(
            "start",
            mapOf("supabaseUrl" to "https://x.supabase.co", "publishableKey" to "key", "snapshotFunction" to "snap", "foregroundService" to false),
        )
        RealtimePushService.readWithoutService(context, reporting(reports))
        assertEquals(3, reports.size)

        // The user picks another language: sent after the next snapshot.
        val locale = Locale.getDefault()
        try {
            Locale.setDefault(Locale.forLanguageTag("pt-BR"))
            RealtimePushService.readWithoutService(context, reporting(reports))
        } finally {
            Locale.setDefault(locale)
        }
        assertEquals(4, reports.size)
        assertEquals("pt-BR", reports[3].getString("locale"))

        // The phone travels to another time zone, and nothing else changes: sent after the next snapshot.
        RealtimePushService.readWithoutService(context, reporting(reports))
        val zone = TimeZone.getDefault()
        val other = if (zone.id == "Asia/Tokyo") "America/Recife" else "Asia/Tokyo"
        try {
            TimeZone.setDefault(TimeZone.getTimeZone(other))
            RealtimePushService.readWithoutService(context, reporting(reports))
        } finally {
            TimeZone.setDefault(zone)
        }
        assertEquals(6, reports.size)
        assertEquals(other, reports[5].getString("timeZone"))
    }

    @Test
    fun startKeepsEachChannelsSoundAndVibrationAndTheColor() {
        SupabaseRealtimePushPlugin().also { it.context = context }.call(
            "start",
            mapOf(
                "supabaseUrl" to "https://x.supabase.co", "publishableKey" to "key", "snapshotFunction" to "snap", "foregroundService" to false,
                "channels" to mapOf("tasks" to "Tasks"), "channelSound" to mapOf("tasks" to "new_task"),
                // What Dart's codec sends: an Integer, or a Long past 32 bits.
                "channelVibration" to mapOf("tasks" to listOf(0, 400, 5_000_000_000L)),
                // An opaque color, past Int.MAX_VALUE: a Long.
                "color" to 0xFFFF6D00L,
                "keepAliveWhileCharging" to true,
                "deliveryReceipts" to true,
                "privateChannel" to true,
                "onScreen" to "silent",
                "replyTimeout" to 7_000,
            ),
        )

        assertEquals(true, store.config?.silentOnScreen)
        assertEquals(7_000L, store.config?.replyTimeout)
        assertEquals(mapOf("tasks" to "new_task"), store.config?.channelSound)
        assertEquals(mapOf("tasks" to listOf(0L, 400L, 5_000_000_000L)), store.config?.channelVibration)
        assertEquals(0xFFFF6D00.toInt(), store.config?.color)
        assertEquals(true, store.config?.keepAliveWhileCharging)
        assertEquals(true, store.config?.deliveryReceipts)
        assertEquals(true, store.config?.privateChannel)
    }

    @Test
    fun startClampsTheReplyTimeoutAndDefaultsTheNewOptions() {
        val plugin = SupabaseRealtimePushPlugin().also { it.context = context }
        val required = mapOf("supabaseUrl" to "https://x.supabase.co", "publishableKey" to "key", "snapshotFunction" to "snap")

        plugin.call("start", required + ("replyTimeout" to 60_000))
        assertEquals(7_000L, store.config?.replyTimeout)

        plugin.call("start", required)
        assertEquals(5_000L, store.config?.replyTimeout)
        assertEquals(false, store.config?.silentOnScreen)
    }

    @Test
    fun aFailedReportIsLoggedOnceAndLeavesTheShadeAndTheLastErrorAlone() {
        running(foregroundService = false)
        val reports = mutableListOf<JSONObject>()

        // A database whose script was not run again since the update.
        repeat(2) { RealtimePushService.readWithoutService(context, reporting(reports, code = 404)) }

        assertEquals(1, reports.size)
        assertEquals(listOf("a"), manager.activeNotifications.map { it.tag })
        assertNull(store.lastError())
        assertEquals(listOf("report not stored: HTTP 404 (PGRST202)"), ShadowLog.getLogsForTag(TAG).map { it.msg }.filter { it.startsWith("report") })
    }

    @Test
    fun aReportAnswered503IsSentAgainAfterTheNextSnapshot() {
        running(foregroundService = false)
        val reports = mutableListOf<JSONObject>()

        // A gateway hiccup, a deploy: then the database stores it, and nothing changes after.
        RealtimePushService.readWithoutService(context, reporting(reports, code = 503))
        repeat(2) { RealtimePushService.readWithoutService(context, reporting(reports)) }

        assertEquals(2, reports.size)
    }

    /** Answers the snapshot with [snapshot] and anything else `true`, keeping each receipt's items as `id@revision`. */
    private fun receipts(snapshot: String, sent: MutableList<List<String>>) = OkHttpClient.Builder().addInterceptor { chain ->
        val request = chain.request()
        val receipt = request.url.encodedPath.endsWith("/$DELIVERED_FUNCTION")
        if (receipt) {
            val body = JSONObject(Buffer().also { request.body!!.writeTo(it) }.readUtf8())
            assertEquals(store.credentials()?.topic, body.getString("p_topic"))
            val items = body.getJSONArray("p_items")
            sent += List(items.length()) { items.getJSONObject(it).let { item -> "${item.getString("id")}@${item.getLong("revision")}" } }
        }
        val answer = if (request.url.encodedPath.endsWith("/snap")) snapshot else "true"
        Response.Builder().request(request).protocol(Protocol.HTTP_1_1).code(200).message("").body(answer.toResponseBody()).build()
    }.build()

    @Test
    fun aReceiptListsWhatThePhonePostedAtARevisionNewToIt() {
        running(foregroundService = false)
        store.config = store.config!!.copy(deliveryReceipts = true)
        val sent = mutableListOf<List<String>>()
        val read = { snapshot: String -> RealtimePushService.readWithoutService(context, receipts(snapshot, sent)) }

        // Alerting or silent, both new to the phone.
        read("""{"notifications":[{"id":"a","revision":1,"title":"Hi"},{"id":"b","revision":1,"title":"Hey","silent":true}]}""")
        // Nothing posted: no request.
        read("""{"notifications":[{"id":"a","revision":1,"title":"Hi"},{"id":"b","revision":1,"title":"Hey","silent":true}]}""")
        // A quiet update of a, a new revision of b.
        read("""{"notifications":[{"id":"a","revision":1,"title":"Hi!"},{"id":"b","revision":2,"title":"Hey"}]}""")
        // A reboot cleared the shade: both are posted again, quietly.
        manager.cancelAll()
        read("""{"notifications":[{"id":"a","revision":1,"title":"Hi!"},{"id":"b","revision":2,"title":"Hey"}]}""")

        assertEquals(listOf(listOf("a@1", "b@1"), listOf("b@2")), sent)
        assertEquals(listOf("a", "b"), manager.activeNotifications.map { it.tag }.sorted())
    }

    @Test
    fun withoutDeliveryReceiptsNoReceiptIsSent() {
        running(foregroundService = false)
        val sent = mutableListOf<List<String>>()

        RealtimePushService.readWithoutService(context, receipts("""{"notifications":[{"id":"a","revision":1,"title":"Hi"}]}""", sent))

        assertEquals(listOf("a"), manager.activeNotifications.map { it.tag })
        assertEquals(emptyList<List<String>>(), sent)
    }

    @Test
    fun aSignalsReadLogsHowLongTheAnswerAndThePostTookAndNothingOfTheNotification() {
        running(foregroundService = false)
        val icon = "https://x/timing.png"
        // The snapshot answers 300 ms after the signal, and its picture 50 ms after that.
        val http = OkHttpClient.Builder().addInterceptor { chain ->
            val picture = chain.request().url.toString() == icon
            ShadowSystemClock.advanceBy(Duration.ofMillis(if (picture) 50 else 300))
            val body = if (picture) "a picture" else """{"notifications":[{"id":"the-key","revision":1,"title":"The title","body":"The text","largeIcon":"$icon"}]}"""
            Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1).code(200).message("").body(body.toResponseBody()).build()
        }.build()
        val read = { signalAt: Long -> readSnapshot(context, http, store.config!!, store.credentials()!!, Shade(context), store, signalAt) }

        read(SystemClock.elapsedRealtime())
        // A join or the watch: no signal to time.
        read(0)

        assertEquals(listOf("the-key"), manager.activeNotifications.map { it.tag })
        assertEquals(
            listOf("timing signal→response=300ms response→posted=50ms"),
            ShadowLog.getLogsForTag(TAG).map { it.msg }.filter { it.startsWith("timing") },
        )
    }

    @Test
    fun aDropBeforeTheJoinIsTheLastErrorOneAfterIsNot() {
        val controller = Robolectric.buildService(RealtimePushService::class.java, Intent()).create()
        val service = controller.get()
        try {
            service.onDropped("socket closed (1000)", joinedForMs = 5_000L)
            assertNull(store.lastError())

            service.onDropped("join refused (error)", joinedForMs = 0L)
            assertEquals("join refused (error)", store.lastError()?.reason)
        } finally {
            controller.destroy()
        }
    }

    @Test
    fun aServerThatDropsSoonAfterEachJoinGetsAGrowingBackoff() {
        shadowOf(context.getSystemService(PowerManager::class.java)).setIsInteractive(true)
        val controller = Robolectric.buildService(RealtimePushService::class.java, Intent()).create()
        val service = controller.get()
        try {
            repeat(3) {
                service.onJoined()
                service.onDropped("closed", joinedForMs = 5_000L)
            }
            assertEquals(3, service.attempt)

            service.onDropped("closed", joinedForMs = Phoenix.LONG_SESSION_MS)
            assertEquals(0, service.attempt)
        } finally {
            controller.destroy()
        }
    }

    @Test
    fun threeRefusalsInARowWaitTheWatchIntervalUntilAJoin() {
        shadowOf(context.getSystemService(PowerManager::class.java)).setIsInteractive(true)
        val controller = Robolectric.buildService(RealtimePushService::class.java, Intent()).create()
        val service = controller.get()
        try {
            repeat(3) { service.onDropped("socket failed HTTP 429: ProtocolException", 0L, refused = true) }
            service.onJoined()
            service.onDropped("socket failed HTTP 429: ProtocolException", 0L, refused = true)

            val delays = ShadowLog.getLogsForTag(TAG).filter { it.msg.startsWith("reconnecting in ") }.map { it.msg.split(" ")[2].toLong() }
            // The third waits the 5 min watch interval; after the join the count starts over.
            assertEquals(listOf(false, false, true, false), delays.map { it == 5 * 60_000L })
        } finally {
            controller.destroy()
        }
    }

    private val retryable = SnapshotResult.Failed("HTTP 500 (57014)", retry = true)

    private fun retryDelays() = ShadowLog.getLogsForTag(TAG).filter { it.msg.startsWith("retrying the snapshot in ") }.map { it.msg.split(" ")[4].toLong() }

    /** Runs [block] on a service created with the screen on, and destroys it after. */
    private fun withService(block: (RealtimePushService) -> Unit) {
        shadowOf(context.getSystemService(PowerManager::class.java)).setIsInteractive(true)
        val controller = Robolectric.buildService(RealtimePushService::class.java, Intent()).create()
        try {
            block(controller.get())
        } finally {
            controller.destroy()
        }
    }

    @Test
    fun aRetryableFailureSchedulesOneRetryThatASuccessOrASignalCancels() = withService { service ->
        service.onRead(retryable)
        assertEquals(1, service.retries)
        assertTrue(retryDelays().single() in 1_000L..3_000L)

        service.onRead(SnapshotResult.Ok(Snapshot(null, emptyList())))
        assertEquals(0, service.retries)

        service.onRead(retryable)
        assertEquals(1, service.retries)
        // Last: it starts a read, and a read running leaves the next failure to it.
        service.onChanged()
        assertEquals(0, service.retries)
    }

    @Test
    fun afterThreeRetriesItLeavesItToTheWatch() = withService { service ->
        repeat(4) { service.onRead(retryable) }

        val delays = retryDelays()
        assertEquals(3, delays.size)
        delays.zip(listOf(2_000L, 4_000L, 8_000L)).forEach { (delay, base) -> assertTrue(delay in base / 2..base * 3 / 2, "$delay") }
    }

    @Test
    fun noRetryForAFailureARetryWillNotFixWithTheScreenOffOrDuringTheLongWait() = withService { service ->
        val power = shadowOf(context.getSystemService(PowerManager::class.java))
        service.onRead(SnapshotResult.Failed("HTTP 404 (PGRST202)"))
        service.onRead(SnapshotResult.Failed("JSONException"))

        power.setIsInteractive(false)
        service.onRead(retryable)

        power.setIsInteractive(true)
        repeat(3) { service.onDropped("socket failed HTTP 429: ProtocolException", 0L, refused = true) }
        service.onRead(retryable)

        assertEquals(emptyList<Long>(), retryDelays())
        assertEquals(0, service.retries)
    }

    private fun reads() = ShadowLog.getLogsForTag(TAG).count { it.msg.startsWith("snapshot failed: ") }

    /** Runs what is due on this looper until [done], which the service's other threads may bring about. */
    private fun ShadowLooper.idleUntil(done: () -> Boolean) {
        repeat(1_000) {
            idle()
            // Again: a message running on the looper's own thread when done() turned true finishes first.
            if (done()) return idle()
            Thread.sleep(10)
        }
        fail("timed out")
    }

    @Test
    fun aReadThatKeepsFailingIsRetriedThreeTimesThenOnlyOnTheNextSignal() {
        // The closed port of running(): every read fails at once with a network error, which a retry may fix.
        running(foregroundService = false)
        shadowOf(context.getSystemService(PowerManager::class.java)).setIsInteractive(true)
        val threads = { Thread.getAllStackTraces().keys.filter { it.name == "supabase-realtime-push" }.toSet() }
        val before = threads()
        val controller = Robolectric.buildService(RealtimePushService::class.java, Intent()).create()
        // The service's own thread, where the retries wait for the clock.
        val looper = shadowOf(((threads() - before).single() as HandlerThread).looper)
        try {
            controller.startCommand(0, 1)
            looper.idle()

            controller.get().onChanged()
            repeat(3) { n ->
                looper.idleUntil { retryDelays().size == n + 1 }
                looper.idleFor(Duration.ofMillis(retryDelays().last()))
            }
            looper.idleUntil { reads() == 4 }
            // Time for any retry the fourth failure would schedule to fire.
            repeat(10) {
                looper.idleFor(Duration.ofMinutes(1))
                Thread.sleep(20)
            }
            assertEquals(4, reads())
            assertEquals(3, retryDelays().size)

            controller.get().onChanged()
            looper.idleUntil { retryDelays().size == 4 }
            assertTrue(retryDelays().last() in 1_000L..3_000L, "the count starts over")
        } finally {
            controller.destroy()
        }
    }

    @Test
    fun itFollowsNetworkChangesOnlyWhileAlive() {
        val connectivity = shadowOf(context.getSystemService(ConnectivityManager::class.java))
        val controller = Robolectric.buildService(RealtimePushService::class.java, Intent()).create()

        assertEquals(1, connectivity.networkCallbacks.size)
        controller.destroy()
        assertTrue(connectivity.networkCallbacks.isEmpty())
    }

    /** The battery's sticky broadcast, which the service reads at each start: [plug] 0 is on battery. */
    private fun plugged(plug: Int) =
        context.sendStickyBroadcast(Intent(Intent.ACTION_BATTERY_CHANGED).putExtra(BatteryManager.EXTRA_PLUGGED, plug))

    /** Starts the service with the screen off and runs [block] with its looper and its charging wake lock, then destroys it. */
    private fun screenOff(block: (RealtimePushService, ShadowLooper, PowerManager.WakeLock) -> Unit) {
        shadowOf(context.getSystemService(PowerManager::class.java)).setIsInteractive(false)
        val threads = { Thread.getAllStackTraces().keys.filter { it.name == "supabase-realtime-push" }.toSet() }
        val before = threads()
        val controller = Robolectric.buildService(RealtimePushService::class.java, Intent()).create()
        val thread = (threads() - before).single() as HandlerThread
        // The last one onCreate makes.
        val charging = ShadowPowerManager.getLatestWakeLock()
        try {
            controller.startCommand(0, 1)
            shadowOf(thread.looper).idle()
            block(controller.get(), shadowOf(thread.looper), charging)
        } finally {
            controller.destroy()
        }
        thread.join(5_000)
        assertFalse(charging.isHeld, "released on stop")
    }

    private fun power(action: String, looper: ShadowLooper) {
        context.sendBroadcast(Intent(action))
        shadowOf(Looper.getMainLooper()).idle()
        looper.idle()
    }

    @Test
    fun turningTheScreenOnReconnectsASocketStillOpening() {
        running(foregroundService = false)
        // A server that accepts and never answers, as a connection that died in sleep looks.
        ServerSocket(0, 2, InetAddress.getByName("127.0.0.1")).use { server ->
            server.soTimeout = 10_000
            store.config = store.config!!.copy(supabaseUrl = "http://127.0.0.1:${server.localPort}")
            screenOff { _, looper, _ ->
                server.accept().use {
                    power(Intent.ACTION_SCREEN_ON, looper)
                    server.accept().close()
                }
            }
        }
    }

    private fun lastDrop() = ShadowLog.getLogsForTag(TAG).last { it.msg.startsWith("reconnecting in ") || it.msg.startsWith("screen off") }.msg

    @Test
    fun pluggedInWithKeepAliveWhileChargingTheSocketOutlivesTheScreen() {
        running(foregroundService = true)
        store.config = store.config!!.copy(keepAliveWhileCharging = true)
        plugged(BatteryManager.BATTERY_PLUGGED_AC)

        screenOff { service, looper, charging ->
            assertTrue(charging.isHeld)
            service.onDropped("socket closed (1000)", joinedForMs = 5_000L)
            assertTrue(lastDrop().startsWith("reconnecting in "))

            plugged(0)
            power(Intent.ACTION_POWER_DISCONNECTED, looper)
            assertFalse(charging.isHeld)
            service.onDropped("socket closed (1000)", joinedForMs = 5_000L)
            assertTrue(lastDrop().startsWith("screen off"))

            power(Intent.ACTION_POWER_CONNECTED, looper)
            assertTrue(charging.isHeld)
        }
    }

    @Test
    fun pluggedInWithoutKeepAliveWhileChargingOrTheForegroundServiceItStillSleeps() {
        plugged(BatteryManager.BATTERY_PLUGGED_USB)
        for ((keepAlive, foregroundService) in listOf(false to true, true to false)) {
            running(foregroundService)
            store.config = store.config!!.copy(keepAliveWhileCharging = keepAlive)

            screenOff { _, looper, charging ->
                power(Intent.ACTION_POWER_CONNECTED, looper)
                assertFalse(charging.isHeld)
            }
        }
    }
}

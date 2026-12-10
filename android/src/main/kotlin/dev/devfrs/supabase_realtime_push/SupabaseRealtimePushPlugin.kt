package dev.devfrs.supabase_realtime_push

import android.Manifest
import android.app.Application
import android.app.NotificationManager
import android.content.ActivityNotFoundException
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import android.security.NetworkSecurityPolicy
import android.util.Log
import androidx.core.app.ActivityCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.MethodChannel.MethodCallHandler
import io.flutter.plugin.common.MethodChannel.Result
import io.flutter.plugin.common.PluginRegistry
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okio.ByteString.Companion.decodeBase64
import org.json.JSONException
import org.json.JSONObject
import kotlin.concurrent.thread

/** The `supabase_realtime_push` MethodChannel (contract §6). The service does the work; this only configures it. */
class SupabaseRealtimePushPlugin :
    FlutterPlugin,
    MethodCallHandler,
    ActivityAware,
    ActivityPluginBinding.OnSaveInstanceStateListener,
    PluginRegistry.NewIntentListener,
    PluginRegistry.RequestPermissionsResultListener {
    private companion object {
        const val PERMISSION_REQUEST = 0x5250
        const val SAVED = "dev.devfrs.supabase_realtime_push.SAVED"
        val FUNCTION_NAME = Regex("^[A-Za-z_][A-Za-z0-9_]*$")

        /** Dart's `PushImportance` names; any other is left out, which means high. */
        val IMPORTANCE = mapOf(
            "high" to NotificationManager.IMPORTANCE_HIGH,
            "medium" to NotificationManager.IMPORTANCE_DEFAULT,
            "low" to NotificationManager.IMPORTANCE_LOW,
            // Only a mark: Shade makes it a HIGH channel that posts alarms.
            "urgent" to NotificationManager.IMPORTANCE_MAX,
        )
    }

    // internal: TapTest attaches to an activity without a Flutter engine, and sets a channel without one.
    internal lateinit var context: Context
    internal var channel: MethodChannel? = null
    private var binding: ActivityPluginBinding? = null
    private var launchTap: Map<String, String?>? = null
    private var tapFromIntent: Map<String, String?>? = null
    /** The focus this engine's Dart set last. */
    private var focus: String? = null
    /** Every call waiting for the permission dialog: one dialog answers them all. */
    private val pendingPermission = mutableListOf<Result>()

    // On the main thread; null once the engine is gone.
    private val toDart: (Map<String, Any?>) -> Unit = { channel?.invokeMethod("snapshot", it) }

    override fun onAttachedToEngine(flutterPluginBinding: FlutterPlugin.FlutterPluginBinding) {
        context = flutterPluginBinding.applicationContext
        (context as? Application)?.let(Focus::follow)
        channel = MethodChannel(flutterPluginBinding.binaryMessenger, "supabase_realtime_push").also { it.setMethodCallHandler(this) }
        LastSnapshot.listen(toDart)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        LastSnapshot.unlisten(toDart)
        channel?.setMethodCallHandler(null)
        channel = null
        // An engine destroyed during a configuration change never gets onDetachedFromActivity.
        BackgroundSnapshot.activities -= this
        // Gone without Dart's setFocus(null) (swiped from recents, say): the next launch must not keep that id out.
        // Only this engine's own focus: the background engine's must not clear the app's.
        if (Focus.id == focus) Focus.id = null
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        attach(binding)
        tapFromIntent = readTap(binding.activity.intent)?.also { launchTap = it }
        restartIfRunning()
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) = attach(binding)

    override fun onDetachedFromActivityForConfigChanges() {
        // This instance stays: an unread launchTap is still a tap for Dart. And in BackgroundSnapshot.activities: the
        // app is still on screen, its engine gets the snapshots.
        tapFromIntent = null
        detach()
    }

    override fun onDetachedFromActivity() {
        BackgroundSnapshot.activities -= this
        detach()
    }

    private fun attach(binding: ActivityPluginBinding) {
        this.binding = binding
        BackgroundSnapshot.activities += this
        binding.addOnNewIntentListener(this)
        binding.addRequestPermissionsResultListener(this)
        binding.addOnSaveStateListener(this)
    }

    private fun detach() {
        binding?.removeOnNewIntentListener(this)
        binding?.removeRequestPermissionsResultListener(this)
        binding?.removeOnSaveStateListener(this)
        binding = null
        answerPermission(false)
    }

    override fun onSaveInstanceState(bundle: Bundle) = bundle.putBoolean(SAVED, true)

    override fun onRestoreInstanceState(bundle: Bundle?) {
        // Recreated after the process died: Android hands back the original intent, key included, so its tap is old.
        if (bundle?.getBoolean(SAVED) == true && launchTap === tapFromIntent) launchTap = null
        tapFromIntent = null
    }

    override fun onMethodCall(call: MethodCall, result: Result) {
        try {
            when (call.method) {
                "device" -> result.success(Store(context).credentialsOrCreate().let { mapOf("topic" to it.topic, "secret" to it.secret) })
                "start" -> start(call, result)
                "stop" -> {
                    stop(call.argument<Boolean>("forgetDevice") == true)
                    result.success(null)
                }
                "status" -> result.success(Store(context).status)
                "lastError" -> result.success(Store(context).lastError()?.let { mapOf("reason" to it.reason, "at" to it.at) })
                "setFocus" -> {
                    val id = call.argument<String>("id")
                    Focus.id = id
                    focus = id
                    // Off the main thread: it waits for a snapshot being posted, which can take seconds.
                    if (id != null && Focus.onScreen) thread { Shade(context).focused(id) }
                    result.success(null)
                }
                "isIgnoringBatteryOptimizations" -> result.success(RealtimePushService.isIgnoringBatteryOptimizations(context))
                "requestIgnoreBatteryOptimizations" -> {
                    requestIgnoreBatteryOptimizations()
                    result.success(null)
                }
                "openConnectedNotificationSettings" -> {
                    openConnectedNotificationSettings()
                    result.success(null)
                }
                "openAutostartSettings" -> result.success(openAutostartSettings())
                "requestNotificationPermission" -> requestNotificationPermission(result)
                "areNotificationsEnabled" -> result.success(Shade(context).enabled())
                "openNotificationSettings" -> {
                    openNotificationSettings()
                    result.success(null)
                }
                "canUseFullScreenIntent" -> result.success(
                    context.declares(Manifest.permission.USE_FULL_SCREEN_INTENT) &&
                        NotificationManagerCompat.from(context).canUseFullScreenIntent(),
                )
                "openFullScreenIntentSettings" -> {
                    openFullScreenIntentSettings()
                    result.success(null)
                }
                "launchTap" -> {
                    result.success(launchTap)
                    launchTap = null
                }
                "lastSnapshot" -> result.success(LastSnapshot.get())
                "onBackgroundSnapshot" -> {
                    // Dart's ints arrive as Integer or Long, by size. A null handler turns it off.
                    val handler = call.argument<Number>("handler")
                    if (handler == null) {
                        Store(context).clearBackgroundHandles()
                    } else {
                        Store(context).saveBackgroundHandles(call.argument<Number>("dispatcher")!!.toLong(), handler.toLong())
                    }
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        } catch (e: Exception) {
            // The class name only: a message could carry the key.
            Log.w(TAG, "${call.method} failed: ${e.javaClass.simpleName}")
            result.error("error", "${call.method} failed: ${e.javaClass.simpleName}", null)
        }
    }

    private fun start(call: MethodCall, result: Result) {
        fun text(name: String) = call.argument<String>(name)?.takeIf { it.isNotBlank() }
        fun bad(message: String) = result.error("bad_arguments", message, null)
        val config = Config(
            // OkHttp's own parse: a URL it refuses (port 70000, say) would crash the service on every start.
            supabaseUrl = text("supabaseUrl")?.takeIf { (it.startsWith("https://") || it.startsWith("http://")) && it.toHttpUrlOrNull() != null }
                ?: return bad("supabaseUrl must be a valid http or https URL"),
            publishableKey = text("publishableKey") ?: return bad("publishableKey is required"),
            snapshotFunction = text("snapshotFunction")?.takeIf { FUNCTION_NAME.matches(it) }
                ?: return bad("snapshotFunction must be a plain SQL function name"),
            channelName = text("channelName"),
            connectedTitle = text("connectedTitle"),
            connectedText = text("connectedText"),
            smallIcon = text("smallIcon"),
            channels = call.argument<Map<String, String>>("channels").orEmpty()
                .filter { (id, name) -> id.isNotBlank() && name.isNotBlank() },
            channelImportance = call.argument<Map<String, String>>("channelImportance").orEmpty()
                .mapNotNull { (id, name) -> IMPORTANCE[name]?.let { id to it } }.toMap(),
            channelSound = call.argument<Map<String, String>>("channelSound").orEmpty(),
            // Dart's ints arrive as Integer or Long, by size.
            channelVibration = call.argument<Map<String, List<Number>>>("channelVibration").orEmpty()
                .mapValues { (_, pattern) -> pattern.map { it.toLong() } },
            foregroundService = call.argument<Boolean>("foregroundService") != false,
            // An opaque ARGB is past Int.MAX_VALUE, so Dart sends a Long: its low 32 bits are the color.
            color = call.argument<Number>("color")?.toInt(),
            keepAliveWhileCharging = call.argument<Boolean>("keepAliveWhileCharging") == true,
            deliveryReceipts = call.argument<Boolean>("deliveryReceipts") == true,
            privateChannel = call.argument<Boolean>("privateChannel") == true,
            silentOnScreen = call.argument<String>("onScreen") == "silent",
            // Dart refuses anything outside the range: past it the repost would miss the shade's 10 s.
            replyTimeout = call.argument<Number>("replyTimeout")?.toLong()?.coerceIn(REPLY_TIMEOUTS_MS) ?: REPLY_TIMEOUT_MS,
        )
        // Without the key in the message: it would reach Dart's logs.
        if (isSecretKey(config.publishableKey)) return bad("publishableKey is a secret or service_role key, which bypasses RLS")
        insecureCleartextHost(config.supabaseUrl, call.argument<Boolean>("allowCleartext") == true)?.let {
            return bad("cleartext http to $it is readable on the network: use https, or start(allowCleartext: true)")
        }
        blockedCleartextHost(config.supabaseUrl, NetworkSecurityPolicy.getInstance()::isCleartextTrafficPermitted)?.let {
            return bad("Android blocks cleartext http to $it: use https, or allow that host in a debug-only network security config")
        }
        val store = Store(context)
        store.credentialsOrCreate()
        store.config = config
        // Reported again after the first snapshot: the row may be new (a new pair, or registered again after `rejected`).
        store.reported = null
        store.status = Store.RUNNING
        try {
            RealtimePushService.start(context)
        } catch (e: Exception) {
            // The status stays running, so a reboot, an app update or the next start retries.
            Log.w(TAG, "the system refused to start the service: ${e.javaClass.simpleName}")
            return result.error("start_failed", "Android refused to start the service: ${e.javaClass.simpleName}", null)
        }
        result.success(null)
    }

    /**
     * Without the battery exemption, Android 12+ lets neither the START_STICKY restart nor the
     * inexact watch alarm start a foreground service from the background: once the system kills
     * the process, the service stays down. The app on screen may start it, so every launch does.
     */
    private fun restartIfRunning() {
        if (Store(context).status != Store.RUNNING) return
        try {
            RealtimePushService.start(context)
        } catch (e: Exception) {
            Log.w(TAG, "service not restarted on launch: ${e.javaClass.simpleName}")
        }
    }

    private fun stop(forgetDevice: Boolean) {
        val store = Store(context)
        // Status first: a snapshot still in flight sees it and leaves the shade alone.
        store.status = Store.STOPPED
        RealtimePushService.stop(context)
        Shade(context).clear()
        LastSnapshot.clear()
        store.clearMemory()
        if (forgetDevice) {
            store.forgetDevice()
            // The previous user's: the next user's launchTap must not return it, nor their shade keep that id out.
            launchTap = null
            Focus.id = null
        }
    }

    /**
     * The direct dialog needs REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, which this package does not
     * declare: Google Play allows it only for some app types, so the app opts in by declaring it.
     * Otherwise the settings list, which needs no permission.
     */
    private fun requestIgnoreBatteryOptimizations() {
        if (RealtimePushService.isIgnoringBatteryOptimizations(context)) return
        openSettings(
            if (context.declares(Manifest.permission.REQUEST_IGNORE_BATTERY_OPTIMIZATIONS)) {
                Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, Uri.parse("package:${context.packageName}"))
            } else {
                Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)
            },
        )
    }

    /**
     * The settings of the "connected" channel alone: turned off there, the notification goes and
     * the service keeps running. Before Android 8 there are no channels, so the app's page.
     */
    private fun openConnectedNotificationSettings() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return openNotificationSettings()
        // The page of a channel that does not exist yet opens empty.
        Shade(context).createChannels(Store(context).config)
        openSettings(
            Intent(Settings.ACTION_CHANNEL_NOTIFICATION_SETTINGS)
                .putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName)
                .putExtra(Settings.EXTRA_CHANNEL_ID, Shade.CONNECTION_CHANNEL),
        )
    }

    /** The app's notification settings, where the user turns them back on. Before Android 8, the app's details page. */
    private fun openNotificationSettings() = openSettings(
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:${context.packageName}"))
        } else {
            Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName)
        },
    )

    /** Where the user lets the app open full screen, Android 14+; below, where nothing needs allowing, the notification settings. */
    private fun openFullScreenIntentSettings() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.UPSIDE_DOWN_CAKE) return openNotificationSettings()
        openSettings(Intent(Settings.ACTION_MANAGE_APP_USE_FULL_SCREEN_INTENT, Uri.parse("package:${context.packageName}")))
    }

    private fun openSettings(intent: Intent) {
        try {
            launch(intent)
        } catch (e: ActivityNotFoundException) {
            Log.w(TAG, "no settings screen for ${intent.action} on this device")
        }
    }

    /**
     * Whether one of [AUTOSTART_SETTINGS] opened. Started without resolving it first, which on Android 11+ would
     * need a `<queries>` entry for each maker's package.
     */
    private fun openAutostartSettings() = AUTOSTART_SETTINGS.any {
        try {
            launch(Intent().setComponent(it))
            true
        } catch (e: ActivityNotFoundException) {
            false
        } catch (e: SecurityException) {
            // Not exported, or behind the maker's own permission on this version.
            false
        }
    }

    private fun launch(intent: Intent) {
        binding?.activity?.startActivity(intent) ?: context.startActivity(intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
    }

    private fun requestNotificationPermission(result: Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return result.success(true)
        val permission = Manifest.permission.POST_NOTIFICATIONS
        if (ContextCompat.checkSelfPermission(context, permission) == PackageManager.PERMISSION_GRANTED) return result.success(true)
        val activity = binding?.activity ?: return result.success(false)
        pendingPermission += result
        // A second call while the dialog shows (a double tap) waits for the same answer.
        if (pendingPermission.size == 1) ActivityCompat.requestPermissions(activity, arrayOf(permission), PERMISSION_REQUEST)
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray): Boolean {
        if (requestCode != PERMISSION_REQUEST) return false
        answerPermission(grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED)
        return true
    }

    private fun answerPermission(granted: Boolean) {
        val waiting = pendingPermission.toList()
        pendingPermission.clear()
        waiting.forEach { it.success(granted) }
    }

    override fun onNewIntent(intent: Intent): Boolean {
        val tap = readTap(intent) ?: return false
        val channel = channel
        if (channel == null) {
            launchTap = tap
            return true
        }
        // Dart refuses it while nothing listens to taps (an error). Until Dart sets its handler, on the app's first call
        // to the package, Flutter holds the latest message and drops an older one (notImplemented). Either way it waits for launchTap.
        val pair = Store(context).credentials()
        val keep = {
            // Held until the app's first call was stop(forgetDevice: true), or made as it ran (no pair), it is the previous user's tap.
            if (pair != null && Store(context).credentials() == pair) launchTap = tap
        }
        channel.invokeMethod(
            "tap",
            tap,
            object : Result {
                override fun success(result: Any?) = Unit

                override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) = keep()

                override fun notImplemented() = keep()
            },
        )
        return true
    }

    /**
     * `{id, data}` from a notification tap, or `null`. The tap counts as a dismissal: autoCancel
     * removes the notification without its delete intent, and the next snapshot would put it back.
     */
    private fun readTap(intent: Intent?): Map<String, String?>? {
        if (intent?.action != Shade.ACTION_TAP) return null
        // Reopened from recents after the process died: Android hands back the original
        // intent, key included, and the old tap would navigate again.
        if ((intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY) != 0) return null
        val id = intent.getStringExtra(Shade.EXTRA_ID)
        // The launch activity is exported: only intents carrying this install's key are taps.
        val genuine = intent.getStringExtra(Shade.EXTRA_KEY) == Store(context).tapKey()
        // Consumed, so the same intent read again (a re-attach) is not a second tap.
        intent.removeExtra(Shade.EXTRA_KEY)
        if (!genuine || id == null) return null
        val revision = intent.getLongExtra(Shade.EXTRA_REVISION, Long.MIN_VALUE)
        // Off the main thread: it waits for a snapshot being posted, which can take seconds.
        thread { Shade(context).dismissed(id, revision) }
        return mapOf("id" to id, "data" to intent.getStringExtra(Shade.EXTRA_DATA))
    }
}

/**
 * The host of an `http` [url] that [permitted] refuses, or null. Apps targeting Android 9+ block cleartext
 * unless they allow it, and OkHttp then fails every request with UnknownServiceException.
 */
internal fun blockedCleartextHost(url: String, permitted: (String) -> Boolean): String? {
    // OkHttp's own parse: the host it asks the policy about.
    val parsed = url.toHttpUrlOrNull() ?: return null
    return parsed.host.takeIf { !parsed.isHttps && !permitted(it) }
}

/**
 * The phone makers' own autostart screens, which `openAutostartSettings` tries in order. These makers kill apps that
 * lack their switch, or never restart them, battery exemption or not (https://dontkillmyapp.com). The screens are
 * undocumented: a system update can move any of them. Each line links to where it comes from.
 */
internal val AUTOSTART_SETTINGS = listOf(
    // Xiaomi, Redmi, POCO: MIUI and HyperOS. https://github.com/judemanutd/AutoStarter/blob/ea5fca55457facb6f97555e20dcd231b39c6995e/autostarter/src/main/java/com/judemanutd/autostarter/AutoStartPermissionHelper.kt#L21-L23
    ComponentName("com.miui.securitycenter", "com.miui.permcenter.autostart.AutoStartManagementActivity"),
    // Huawei, and Honor on EMUI. https://github.com/judemanutd/AutoStarter/blob/ea5fca55457facb6f97555e20dcd231b39c6995e/autostarter/src/main/java/com/judemanutd/autostarter/AutoStartPermissionHelper.kt#L53-L55
    ComponentName("com.huawei.systemmanager", "com.huawei.systemmanager.startupmgr.ui.StartupNormalAppListActivity"),
    // Older EMUI. https://github.com/judemanutd/AutoStarter/blob/ea5fca55457facb6f97555e20dcd231b39c6995e/autostarter/src/main/java/com/judemanutd/autostarter/AutoStartPermissionHelper.kt#L45-L47
    ComponentName("com.huawei.systemmanager", "com.huawei.systemmanager.optimize.process.ProtectActivity"),
    // Oppo and Realme (ColorOS). https://github.com/judemanutd/AutoStarter/blob/ea5fca55457facb6f97555e20dcd231b39c6995e/autostarter/src/main/java/com/judemanutd/autostarter/AutoStartPermissionHelper.kt#L63-L66
    ComponentName("com.coloros.safecenter", "com.coloros.safecenter.permission.startup.StartupAppListActivity"),
    // Older ColorOS. https://github.com/judemanutd/AutoStarter/blob/ea5fca55457facb6f97555e20dcd231b39c6995e/autostarter/src/main/java/com/judemanutd/autostarter/AutoStartPermissionHelper.kt#L69-L70
    ComponentName("com.coloros.safecenter", "com.coloros.safecenter.startupapp.StartupAppListActivity"),
    // Older Oppo. https://github.com/judemanutd/AutoStarter/blob/ea5fca55457facb6f97555e20dcd231b39c6995e/autostarter/src/main/java/com/judemanutd/autostarter/AutoStartPermissionHelper.kt#L64-L68
    ComponentName("com.oppo.safe", "com.oppo.safe.permission.startup.StartupAppListActivity"),
    // OnePlus on OxygenOS. https://github.com/judemanutd/AutoStarter/blob/ea5fca55457facb6f97555e20dcd231b39c6995e/autostarter/src/main/java/com/judemanutd/autostarter/AutoStartPermissionHelper.kt#L108-L110
    ComponentName("com.oneplus.security", "com.oneplus.security.chainlaunch.view.ChainLaunchAppListActivity"),
    // Vivo and iQOO. https://github.com/judemanutd/AutoStarter/blob/ea5fca55457facb6f97555e20dcd231b39c6995e/autostarter/src/main/java/com/judemanutd/autostarter/AutoStartPermissionHelper.kt#L78-L81
    ComponentName("com.vivo.permissionmanager", "com.vivo.permissionmanager.activity.BgStartUpManagerActivity"),
    // https://github.com/judemanutd/AutoStarter/blob/ea5fca55457facb6f97555e20dcd231b39c6995e/autostarter/src/main/java/com/judemanutd/autostarter/AutoStartPermissionHelper.kt#L77-L79
    ComponentName("com.iqoo.secure", "com.iqoo.secure.ui.phoneoptimize.AddWhiteListActivity"),
    // https://github.com/judemanutd/AutoStarter/blob/ea5fca55457facb6f97555e20dcd231b39c6995e/autostarter/src/main/java/com/judemanutd/autostarter/AutoStartPermissionHelper.kt#L82-L83
    ComponentName("com.iqoo.secure", "com.iqoo.secure.ui.phoneoptimize.BgStartUpManager"),
)

/** Whether the app's manifest asks for [permission]: how an app opts in to one Google Play reviews, which this package never declares. */
internal fun Context.declares(permission: String): Boolean =
    packageManager.getPackageInfo(packageName, PackageManager.GET_PERMISSIONS).requestedPermissions?.contains(permission) == true

/** Where `http` is local development: this device, or the emulator's host. */
private val LOCAL_HOSTS = setOf("localhost", "127.0.0.1", "::1", "10.0.2.2")

/** The host of an `http` [url] outside local development, where others on the network read the traffic, or null. */
internal fun insecureCleartextHost(url: String, allowCleartext: Boolean): String? =
    blockedCleartextHost(url) { allowCleartext || it in LOCAL_HOSTS }

/** A key that bypasses RLS: a secret key, or a legacy JWT whose payload says service_role. One that does not parse passes. */
internal fun isSecretKey(key: String): Boolean {
    val trimmed = key.trim()
    if (trimmed.startsWith("sb_secret_")) return true
    if (!Phoenix.isJwt(trimmed)) return false
    val payload = trimmed.split('.')[1].decodeBase64()?.utf8() ?: return false
    return try {
        JSONObject(payload).optString("role") == "service_role"
    } catch (e: JSONException) {
        false
    }
}

package dev.devfrs.supabase_realtime_push

import android.content.Context
import android.os.Build
import android.util.Log
import androidx.core.app.NotificationManagerCompat
import okhttp3.OkHttpClient
import org.json.JSONArray
import org.json.JSONObject
import java.util.Locale
import java.util.TimeZone

/** The SQL function that keeps what the phone says about itself (contract §7). */
internal const val REPORT_FUNCTION = "realtime_push_report"

/**
 * Why this phone may miss notifications, for `realtime_push_device_health`, and its language and time
 * zone, for a `realtime_push_snapshot_for` that writes in them: settings, versions, the language and
 * the time zone only, never what a notification says or anything that names the phone or its user.
 */
internal fun deviceInfo(context: Context, config: Config): JSONObject {
    val notifications = NotificationManagerCompat.from(context)
    // Empty before Android 8, which has no channels.
    val muted = notifications.notificationChannelsCompat.filter { it.importance == NotificationManagerCompat.IMPORTANCE_NONE }.map { it.id }.sorted()
    return JSONObject()
        .put("exempt", RealtimePushService.isIgnoringBatteryOptimizations(context))
        .put("notifications", notifications.areNotificationsEnabled())
        .put("mutedChannels", JSONArray(muted))
        .put("foregroundService", config.foregroundService)
        .put("sdk", Build.VERSION.SDK_INT)
        .put("appVersion", context.packageManager.getPackageInfo(context.packageName, 0).versionName)
        // A new language or time zone is sent after the next snapshot, like any other change here.
        .put("locale", Locale.getDefault().toLanguageTag())
        .put("timeZone", TimeZone.getDefault().id)
}

/**
 * Sends [deviceInfo] when it differs from the last one sent, so checking costs no request. Blocking:
 * off the main thread. A failure is only logged: it never touches the shade or `lastError`.
 */
internal fun reportIfChanged(context: Context, http: OkHttpClient, config: Config, credentials: Credentials, store: Store) {
    try {
        val info = deviceInfo(context, config)
        if (store.reported == info.toString()) return
        val body = JSONObject().put("p_topic", credentials.topic).put("p_secret", credentials.secret).put("p_info", info)
        http.newCall(rpcRequest(config, REPORT_FUNCTION, body)).execute().use { response ->
            if (!response.isSuccessful) Log.w(TAG, "report not stored: ${failureReason(response)}")
            // A 5xx, 408 or 429 may pass, as for the snapshot: tried again after the next snapshot.
            if (Phoenix.snapshotRetryable(response.code)) return
        }
        // Any other answer counts as sent: a database without the function (the script not run again)
        // would otherwise cost a request, and a log line, on every snapshot.
        store.reported = info.toString()
    } catch (e: Exception) {
        // No answer: tried again after the next snapshot.
        Log.w(TAG, "report not sent: ${e.javaClass.simpleName}")
    }
}

/** The SQL function that keeps which notifications reached this phone's shade (contract §7). */
internal const val DELIVERED_FUNCTION = "realtime_push_delivered"

/**
 * With `deliveryReceipts`, tells the database [delivered] reached this phone, as `{id, revision}` only. One
 * request, never retried: a lost receipt is only a missing row. Blocking: off the main thread. A failure is only logged.
 */
internal fun sendReceipts(http: OkHttpClient, config: Config, credentials: Credentials, delivered: List<SnapshotNotification>) {
    if (!config.deliveryReceipts || delivered.isEmpty()) return
    val items = JSONArray(delivered.map { JSONObject().put("id", it.id).put("revision", it.revision) })
    val body = JSONObject().put("p_topic", credentials.topic).put("p_secret", credentials.secret).put("p_items", items)
    try {
        http.newCall(rpcRequest(config, DELIVERED_FUNCTION, body)).execute().use { response ->
            if (!response.isSuccessful) Log.w(TAG, "receipts not stored: ${failureReason(response)}")
        }
    } catch (e: Exception) {
        Log.w(TAG, "receipts not sent: ${e.javaClass.simpleName}")
    }
}

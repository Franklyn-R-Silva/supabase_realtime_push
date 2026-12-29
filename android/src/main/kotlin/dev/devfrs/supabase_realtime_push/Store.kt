package dev.devfrs.supabase_realtime_push

import android.content.Context
import android.util.Base64
import org.json.JSONObject
import java.io.File
import java.security.SecureRandom

internal const val TAG = "SupabaseRealtimePush"

/** What `start` received, kept so the service can come back after a reboot without Dart. */
internal data class Config(
    val supabaseUrl: String,
    val publishableKey: String,
    val snapshotFunction: String,
    /** This and the next two: null uses the plugin's string resource, which follows the phone's language. */
    val channelName: String?,
    val connectedTitle: String?,
    val connectedText: String?,
    val smallIcon: String?,
    /** Extra message channels, id to the name users see in settings. */
    val channels: Map<String, String> = emptyMap(),
    /** A [channels] id to its `NotificationManager.IMPORTANCE_*`; a missing id is high. */
    val channelImportance: Map<String, Int> = emptyMap(),
    /** A [channels] id to its sound's name in the app's `res/raw`; a missing id has the default sound. */
    val channelSound: Map<String, String> = emptyMap(),
    /** A [channels] id to its vibration pattern in milliseconds; a missing id has the default vibration. */
    val channelVibration: Map<String, List<Long>> = emptyMap(),
    /** False: never the "connected" notification; without the exemption the service then runs only while the app is open. */
    val foregroundService: Boolean = true,
    /** The accent color (ARGB) of every notification the package posts; null keeps Android's. */
    val color: Int? = null,
    /** With [foregroundService]: while plugged in, a wake lock keeps the socket open with the screen off. */
    val keepAliveWhileCharging: Boolean = false,
    /** Send `realtime_push_delivered` for what the shade posts new (contract §7). */
    val deliveryReceipts: Boolean = false,
    /** Join the topic as a private channel (contract §2); the project must signal it private too. */
    val privateChannel: Boolean = false,
    /** `onScreen: silent`: while the app is on screen, nothing new is posted and nothing alerts (contract §4). */
    val silentOnScreen: Boolean = false,
    /** How long a reply waits for the server, in milliseconds (contract §9). */
    val replyTimeout: Long = REPLY_TIMEOUT_MS,
)

internal data class Credentials(val topic: String, val secret: String)

/**
 * What reconciliation remembers between snapshots, by id: the last revision alerted, the
 * revision the user dismissed, and the [signature] of what is in the shade.
 */
internal data class Memory(
    val alerted: Map<String, Long> = emptyMap(),
    val dismissed: Map<String, Long> = emptyMap(),
    val posted: Map<String, String> = emptyMap(),
)

/** A failure the service logged, and when, in milliseconds since the epoch. */
internal data class LastError(val reason: String, val at: Long)

/** The package's private storage. Never log what comes out of here. */
internal class Store(context: Context) {
    companion object {
        const val STOPPED = "stopped"
        const val RUNNING = "running"
        const val REJECTED = "rejected"
        const val UNREGISTERED = "unregistered"

        private const val FILE = "dev.devfrs.supabase_realtime_push"
        private const val TAP_KEY = "tapKey"
        private const val STATUS = "status"
        private const val ALERTED = "alerted"
        private const val DISMISSED = "dismissed"
        private const val POSTED = "posted"
        private const val LAST_ERROR = "lastError"
        private const val LAST_ERROR_AT = "lastErrorAt"
        private const val REPORTED = "reported"
        private const val BACKGROUND_DISPATCHER = "backgroundDispatcher"
        private const val BACKGROUND_HANDLER = "backgroundHandler"
        private val LOCK = Any()

        private fun randomToken(): String {
            val bytes = ByteArray(32).also { SecureRandom().nextBytes(it) }
            return Base64.encodeToString(bytes, Base64.URL_SAFE or Base64.NO_PADDING or Base64.NO_WRAP)
        }
    }

    private val prefs = context.applicationContext.getSharedPreferences(FILE, Context.MODE_PRIVATE)
    private val device = CredentialsFile(File(context.applicationContext.noBackupFilesDir, "$FILE.device"))

    fun credentials(): Credentials? = synchronized(LOCK) { device.read() }

    fun credentialsOrCreate(): Credentials = synchronized(LOCK) {
        device.read() ?: Credentials(randomToken(), randomToken()).also {
            device.write(it)
            // Restored from a backup, it is about another phone's pair.
            prefs.edit().remove(STATUS).commit()
        }
    }

    /** The tap key too: an intent of the previous pair that outlived its notification (a Wear OS copy, say) then fails its check. */
    fun forgetDevice() = synchronized(LOCK) {
        device.delete()
        prefs.edit().remove(TAP_KEY).commit()
    }

    /**
     * A per-pair key on every intent of a notification: the launch activity is exported, so anyone can send it
     * extras, and the Reply intent is mutable. A new one after [forgetDevice].
     */
    fun tapKey(): String = synchronized(LOCK) {
        prefs.getString(TAP_KEY, null) ?: randomToken().also { prefs.edit().putString(TAP_KEY, it).commit() }
    }

    var config: Config?
        get() {
            return Config(
                supabaseUrl = prefs.getString("supabaseUrl", null) ?: return null,
                // Trimmed: 0.1.0 saved a trailing newline, and apps call start again only once unregistered or rejected.
                publishableKey = prefs.getString("publishableKey", null)?.trim() ?: return null,
                snapshotFunction = prefs.getString("snapshotFunction", null) ?: return null,
                channelName = prefs.getString("channelName", null),
                connectedTitle = prefs.getString("connectedTitle", null),
                connectedText = prefs.getString("connectedText", null),
                smallIcon = prefs.getString("smallIcon", null),
                channels = readMap("channels") { json, id -> json.optString(id) },
                channelImportance = readMap("channelImportance") { json, id -> json.optInt(id) },
                channelSound = readMap("channelSound") { json, id -> json.optString(id) },
                channelVibration = readMap("channelVibration") { json, id ->
                    json.optJSONArray(id)?.let { pattern -> List(pattern.length()) { pattern.optLong(it) } }.orEmpty()
                },
                foregroundService = prefs.getBoolean("foregroundService", true),
                color = prefs.getString("color", null)?.toIntOrNull(),
                keepAliveWhileCharging = prefs.getBoolean("keepAliveWhileCharging", false),
                deliveryReceipts = prefs.getBoolean("deliveryReceipts", false),
                privateChannel = prefs.getBoolean("privateChannel", false),
                silentOnScreen = prefs.getBoolean("silentOnScreen", false),
                replyTimeout = prefs.getLong("replyTimeout", REPLY_TIMEOUT_MS),
            )
        }
        set(value) {
            // putString(key, null) removes the key.
            prefs.edit()
                .putString("supabaseUrl", value?.supabaseUrl)
                .putString("publishableKey", value?.publishableKey)
                .putString("snapshotFunction", value?.snapshotFunction)
                .putString("channelName", value?.channelName)
                .putString("connectedTitle", value?.connectedTitle)
                .putString("connectedText", value?.connectedText)
                .putString("smallIcon", value?.smallIcon)
                .putString("channels", value?.channels?.let { JSONObject(it).toString() })
                .putString("channelImportance", value?.channelImportance?.let { JSONObject(it).toString() })
                .putString("channelSound", value?.channelSound?.let { JSONObject(it).toString() })
                .putString("channelVibration", value?.channelVibration?.let { JSONObject(it).toString() })
                .putBoolean("foregroundService", value?.foregroundService ?: true)
                .putString("color", value?.color?.toString())
                .putBoolean("keepAliveWhileCharging", value?.keepAliveWhileCharging ?: false)
                .putBoolean("deliveryReceipts", value?.deliveryReceipts ?: false)
                .putBoolean("privateChannel", value?.privateChannel ?: false)
                .putBoolean("silentOnScreen", value?.silentOnScreen ?: false)
                .putLong("replyTimeout", value?.replyTimeout ?: REPLY_TIMEOUT_MS)
                .commit()
        }

    // Auto Backup restores these prefs on a reinstall or a new phone, but not the device
    // file: without a pair nothing can run, whatever the restored status says. Nor before its first
    // start: STOPPED is only a stop()'s, since apps never start that again on their own.
    var status: String
        get() = if (credentials() == null) UNREGISTERED else prefs.getString(STATUS, null) ?: UNREGISTERED
        set(value) {
            synchronized(LOCK) { prefs.edit().putString(STATUS, value).commit() }
        }

    /** Sets [to] only while the status is still [from]: a write that came first, such as stop()'s, wins. */
    fun changeStatus(from: String, to: String): Boolean = synchronized(LOCK) {
        (status == from).also { if (it) status = to }
    }

    fun memory() = Memory(
        alerted = readMap(ALERTED) { json, id -> json.optLong(id) },
        dismissed = readMap(DISMISSED) { json, id -> json.optLong(id) },
        posted = readMap(POSTED) { json, id -> json.optString(id) },
    )

    fun saveMemory(memory: Memory) {
        prefs.edit()
            .putString(ALERTED, JSONObject(memory.alerted).toString())
            .putString(DISMISSED, JSONObject(memory.dismissed).toString())
            .putString(POSTED, JSONObject(memory.posted).toString())
            .apply()
    }

    fun clearMemory() {
        prefs.edit().remove(ALERTED).remove(DISMISSED).remove(POSTED).apply()
    }

    /** The latest failure, or null once a snapshot worked. */
    fun lastError(): LastError? {
        val reason = prefs.getString(LAST_ERROR, null) ?: return null
        return LastError(reason, prefs.getLong(LAST_ERROR_AT, 0))
    }

    /** [reason] reaches Dart: only the short reasons the service logs, never a key, the secret or what a notification says. */
    fun saveError(reason: String) {
        prefs.edit().putString(LAST_ERROR, reason).putLong(LAST_ERROR_AT, System.currentTimeMillis()).apply()
    }

    fun clearError() {
        prefs.edit().remove(LAST_ERROR).remove(LAST_ERROR_AT).apply()
    }

    /** The last [deviceInfo] sent to `realtime_push_report`, as JSON; null sends the next one whatever it says. */
    var reported: String?
        get() = prefs.getString(REPORTED, null)
        set(value) {
            prefs.edit().putString(REPORTED, value).apply()
        }

    /** `onBackgroundSnapshot`'s callback handles, the package's dispatcher and the app's handler, or null for none. */
    fun backgroundHandles(): Pair<Long, Long>? =
        if (prefs.contains(BACKGROUND_HANDLER)) prefs.getLong(BACKGROUND_DISPATCHER, 0) to prefs.getLong(BACKGROUND_HANDLER, 0) else null

    fun saveBackgroundHandles(dispatcher: Long, handler: Long) {
        prefs.edit().putLong(BACKGROUND_DISPATCHER, dispatcher).putLong(BACKGROUND_HANDLER, handler).apply()
    }

    fun clearBackgroundHandles() {
        prefs.edit().remove(BACKGROUND_DISPATCHER).remove(BACKGROUND_HANDLER).apply()
    }

    private fun <T> readMap(key: String, value: (JSONObject, String) -> T): Map<String, T> {
        val json = try {
            JSONObject(prefs.getString(key, null) ?: return emptyMap())
        } catch (e: Exception) {
            return emptyMap()
        }
        return json.keys().asSequence().associateWith { value(json, it) }
    }
}

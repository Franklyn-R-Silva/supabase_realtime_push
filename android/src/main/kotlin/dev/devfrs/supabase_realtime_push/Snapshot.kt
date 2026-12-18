package dev.devfrs.supabase_realtime_push

import android.util.Log
import okhttp3.Call
import okhttp3.EventListener
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import org.json.JSONArray
import org.json.JSONObject
import java.io.IOException
import java.net.InetSocketAddress
import java.net.Proxy

/** One entry of the snapshot (contract §3). [data] stays a JSON string: Dart decodes it. */
internal data class SnapshotNotification(
    val id: String,
    val revision: Long,
    val title: String,
    val body: String?,
    val silent: Boolean,
    val data: String?,
    /** Offer a Reply action; the text goes to `realtime_push_reply`. */
    val reply: Boolean = false,
    /** One of the channel ids given to `start`; anything else posts to the default channel. */
    val channel: String? = null,
    /** An https URL of a picture shown beside the text, such as the sender's avatar. */
    val largeIcon: String? = null,
    /** When it happened, in milliseconds since the epoch; shown next to the title. */
    val time: Long? = null,
    /** Offer a "Mark as read" action; it goes to `realtime_push_read`. */
    val markRead: Boolean = false,
    /** `"hidden"` keeps it off a secure lock screen; `"redacted"` shows [publicTitle] there instead; `null`, Android's default. */
    val lockScreen: String? = null,
    /** The only text a `"redacted"` notification shows on a secure lock screen. */
    val publicTitle: String? = null,
    /** When it stops being true, in milliseconds since the epoch on the server's clock. */
    val expiresAt: Long? = null,
    /** An https URL of a picture shown under the text when the notification is expanded. */
    val image: String? = null,
    /** Entries that share it are bundled in the shade, under one summary of their own. */
    val group: String? = null,
    /** A progress bar, as `setProgress` takes it. */
    val progress: Progress? = null,
    /** Posted with `setOngoing`: before Android 14 the user cannot swipe it away. */
    val ongoing: Boolean = false,
    /** Buttons whose id goes to `realtime_push_action`; at most 3, as Android shows no more. */
    val actions: List<SnapshotAction> = emptyList(),
    /** A person's name: posted as a conversation (`MessagingStyle`), [body] being their latest message and [largeIcon] their picture. */
    val sender: String? = null,
    /** With [sender], the name of a group conversation. */
    val conversationTitle: String? = null,
)

/** [indeterminate]: a bar with no end known; [value] and [max] are then 0. */
internal data class Progress(val value: Int, val max: Int, val indeterminate: Boolean = false)

/** One of an entry's `actions`: [title] is the button's label. */
internal data class SnapshotAction(val id: String, val title: String)

/**
 * [more]: how many notifications the snapshot left out, shown as one "+N more". [clockOffset]: the
 * server's clock minus the phone's, in milliseconds, from the response's `Date` header; 0 without one.
 */
internal data class Snapshot(val badge: Int?, val notifications: List<SnapshotNotification>, val more: Int = 0, val clockOffset: Long = 0)

internal sealed class SnapshotResult {
    data class Ok(val snapshot: Snapshot) : SnapshotResult()

    /** The server answered `null`: this topic/secret pair is not registered. */
    object Rejected : SnapshotResult()

    /** [retry]: a network error, a timeout or a status that [Phoenix.snapshotRetryable] says may pass. */
    data class Failed(val reason: String, val retry: Boolean = false) : SnapshotResult()
}

/** The most of a snapshot's body read: a longer one fails the read (contract §3). */
private const val MAX_BODY = 1L shl 20

/** Android shows at most 50 notifications per app and drops the rest without an error. */
private const val MAX_NOTIFICATIONS = 50

/** Every intent of a notification carries its `data`: past the binder's limit, posting it fails. FCM's limit. */
private const val MAX_DATA = 4096

/**
 * `null` for a JSON `null` body. Entries missing a required field are skipped, unknown
 * fields are ignored, and anything that is not a JSON object throws. An entry whose `data`
 * is over [MAX_DATA] bytes is dropped, calling [onDropped]; only the first [MAX_NOTIFICATIONS] are kept.
 * realtime_push_check in supabase/realtime_push.sql mirrors this and [parseNotification]: change them together.
 */
internal fun parseSnapshot(text: String, onDropped: () -> Unit = {}): Snapshot? {
    val trimmed = text.trim()
    if (trimmed == "null") return null
    val json = JSONObject(trimmed)
    val list = json.optJSONArray("notifications")
    val notifications = (0 until (list?.length() ?: 0))
        .mapNotNull { list?.optJSONObject(it)?.let(::parseNotification) }
        .filter { n ->
            val fits = (n.data?.toByteArray()?.size ?: 0) <= MAX_DATA
            if (!fits) onDropped()
            fits
        }
        .distinctBy { it.id }
        .take(MAX_NOTIFICATIONS)
    return Snapshot(
        (json.opt("badge") as? Number)?.toInt()?.coerceAtLeast(0),
        notifications,
        (json.opt("more") as? Number)?.toInt()?.coerceAtLeast(0) ?: 0,
    )
}

private fun parseNotification(json: JSONObject): SnapshotNotification? {
    val id = json.opt("id") as? String
    val revision = json.opt("revision") as? Number
    val title = json.opt("title") as? String
    if (id.isNullOrEmpty() || revision == null || title == null) return null
    // Not empty: Android refuses a shortcut without a label and a conversation's person without a name.
    val sender = (json.opt("sender") as? String)?.takeIf { it.isNotEmpty() }
    return SnapshotNotification(
        id = id,
        revision = revision.toLong(),
        title = title,
        body = json.opt("body") as? String,
        silent = json.opt("silent") as? Boolean ?: false,
        data = json.optJSONObject("data")?.toString(),
        reply = json.opt("reply") as? Boolean ?: false,
        channel = json.opt("channel") as? String,
        largeIcon = pictureUrl(json.opt("largeIcon")),
        time = (json.opt("time") as? Number)?.toLong(),
        markRead = json.opt("markRead") as? Boolean ?: false,
        // Any other value (a typo, a newer contract's) errs on the private side: off the lock screen, still in the shade.
        lockScreen = if (json.isNull("lockScreen")) null else if (json.opt("lockScreen") == "redacted") "redacted" else "hidden",
        publicTitle = json.opt("publicTitle") as? String,
        expiresAt = (json.opt("expiresAt") as? Number)?.toLong(),
        // One style per notification: a conversation shows none, so none is downloaded or compared.
        image = pictureUrl(json.opt("image"))?.takeIf { sender == null },
        group = json.opt("group") as? String,
        progress = progress(json.opt("progress")),
        ongoing = json.opt("ongoing") as? Boolean ?: false,
        actions = parseActions(json.optJSONArray("actions")),
        sender = sender,
        conversationTitle = (json.opt("conversationTitle") as? String)?.takeIf { it.isNotEmpty() },
    )
}

/** `{"indeterminate": true}`, or whole numbers with 0 <= value <= max and max > 0; anything else is no bar. */
private fun progress(value: Any?): Progress? {
    val json = value as? JSONObject ?: return null
    if (json.opt("indeterminate") == true) return Progress(0, 0, indeterminate = true)
    // Not an Int: a fraction, a string or past 32 bits, none of which setProgress takes.
    val n = json.opt("value") as? Int ?: return null
    val max = json.opt("max") as? Int ?: return null
    return if (max > 0 && n in 0..max) Progress(n, max) else null
}

/** Items without a non-empty string `id` and `title` are skipped, a repeated id keeps the first, and 3 are kept. */
internal fun parseActions(list: JSONArray?): List<SnapshotAction> = (0 until (list?.length() ?: 0))
    .mapNotNull { i ->
        val item = list?.optJSONObject(i)
        val id = item?.opt("id") as? String
        val title = item?.opt("title") as? String
        if (id.isNullOrEmpty() || title.isNullOrEmpty()) null else SnapshotAction(id, title)
    }
    .distinctBy { it.id }
    .take(3)

/** [actions] as the snapshot lists them: in the reconcile signature and the intents that carry an entry. */
internal fun actionsJson(actions: List<SnapshotAction>): String =
    JSONArray(actions.map { JSONObject().put("id", it.id).put("title", it.title) }).toString()

/** [value] if it is an https URL whose host is not a private IP literal: the phone downloads it with the app closed. */
private fun pictureUrl(value: Any?): String? = (value as? String)?.takeIf { it.startsWith("https://") && !isPrivateIpHost(it) }

private val JSON_TYPE = "application/json; charset=utf-8".toMediaType()

/** A call to a SQL function as the anon role; the device's pair in [body] is the only credential. */
internal fun rpcRequest(config: Config, function: String, body: JSONObject): Request = Request.Builder()
    .url("${config.supabaseUrl.trimEnd('/')}/rest/v1/rpc/$function")
    // No Authorization header: the new keys are not JWTs, and the gateway applies the anon role without one.
    .header("apikey", config.publishableKey)
    // The SQL creates the functions in public; without this PostgREST looks in the first exposed schema.
    .header("Content-Profile", "public")
    .header("Accept", "application/json")
    .post(body.toString().toRequestBody(JSON_TYPE))
    .build()

/** PostgREST's error `code`: its own (`PGRST202`) or a SQLSTATE (`42P01`). */
private val ERROR_CODE = Regex("\"code\"\\s*:\\s*\"([A-Z0-9]{5,8})\"")

/**
 * `HTTP 404 (PGRST202)` for a failed call, or the status alone when the body has no code (the
 * gateway's own errors) or the call succeeded. Never the message, details or hint: they can carry
 * table names or data.
 */
internal fun failureReason(response: Response): String {
    val code = if (response.isSuccessful) null else try {
        // The first KB only, so a large error page costs nothing.
        ERROR_CODE.find(response.peekBody(1024).string())?.groupValues?.get(1)
    } catch (e: Exception) {
        null
    }
    return if (code == null) "HTTP ${response.code}" else "HTTP ${response.code} ($code)"
}

/**
 * What one snapshot read moved, for the debug `bytes snapshot` line (doc/measurements.md). Headers are counted as
 * HTTP/1.1 writes them, so HTTP/2 (HPACK) sends fewer; the response body as it came, before gzip is undone.
 */
internal class ReadBytes : EventListener() {
    /** A connection was opened for this read: DNS, TCP and the TLS handshake are in its traffic. */
    var newConnection = false
    var requestHeaders = 0L
    var requestBody = 0L
    var responseHeaders = 0L
    var responseBody = 0L

    override fun connectStart(call: Call, inetSocketAddress: InetSocketAddress, proxy: Proxy) {
        newConnection = true
    }

    override fun requestHeadersEnd(call: Call, request: Request) {
        requestHeaders = request.headers.byteCount()
    }

    override fun requestBodyEnd(call: Call, byteCount: Long) {
        requestBody = byteCount
    }

    override fun responseHeadersEnd(call: Call, response: Response) {
        responseHeaders = response.headers.byteCount()
    }

    override fun responseBodyEnd(call: Call, byteCount: Long) {
        responseBody = byteCount
    }

    override fun toString() =
        "connection=${if (newConnection) "new" else "reused"} request=$requestHeaders+$requestBody response=$responseHeaders+$responseBody"
}

/** Blocking: call it off the main thread. Never put the response body in a log. [bytes] counts what the read moved. */
internal fun fetchSnapshot(client: OkHttpClient, config: Config, credentials: Credentials, bytes: ReadBytes? = null): SnapshotResult {
    val body = JSONObject().put("p_topic", credentials.topic).put("p_secret", credentials.secret)
    // A URL or key OkHttp refuses, saved by 0.1.0 before start checked them (port 70000, a BOM before the key):
    // rejected, so the app starts again with the right ones. A retry would fail the same way.
    val request = try {
        rpcRequest(config, config.snapshotFunction, body)
    } catch (e: IllegalArgumentException) {
        Log.w(TAG, "the saved supabaseUrl or publishableKey cannot be sent")
        return SnapshotResult.Rejected
    }
    return try {
        // A client of its own shares the connection pool, so a reused connection stays reused.
        val http = if (bytes == null) client else client.newBuilder().eventListener(bytes).build()
        http.newCall(request).execute().use { response ->
            if (!response.isSuccessful) return SnapshotResult.Failed(failureReason(response), Phoenix.snapshotRetryable(response.code))
            val source = response.body?.source()
            // request() is true only when more than the limit is there; otherwise the whole body is buffered.
            if (source?.request(MAX_BODY + 1) == true) return SnapshotResult.Failed("snapshot too large")
            // Never which entry: its id or title can name a person.
            val snapshot = parseSnapshot(source?.buffer?.readUtf8().orEmpty()) { Log.w(TAG, "snapshot entry dropped: data over 4 KB") }
            // Fleet phones often have a wrong clock: expiresAt is measured against the server's.
            val offset = response.headers.getDate("Date")?.let { it.time - System.currentTimeMillis() } ?: 0L
            if (snapshot == null) SnapshotResult.Rejected else SnapshotResult.Ok(snapshot.copy(clockOffset = offset))
        }
    } catch (e: Exception) {
        // OkHttp's timeouts are IOExceptions too. Anything else (a body that is not a snapshot) a retry will not fix.
        SnapshotResult.Failed(e.javaClass.simpleName, retry = e is IOException)
    }
}

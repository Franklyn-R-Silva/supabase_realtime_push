package dev.devfrs.supabase_realtime_push

import android.util.Log
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import org.json.JSONObject
import java.util.concurrent.TimeUnit

/** The SQL function that takes a reply typed in the shade (contract §9). */
internal const val REPLY_FUNCTION = "realtime_push_reply"

/** A button or Mark as read is sent from a receiver, where the service's client may not exist: the snapshot's timeout. */
internal val actionHttp = OkHttpClient.Builder().callTimeout(10, TimeUnit.SECONDS).build()

/**
 * After a call that failed: a connection that died without a word (a NAT that forgot it, a Wi-Fi without internet) stays
 * in OkHttp's pool, since a call timeout ends only the call over HTTP/2, and every later call would time out on it too.
 */
internal fun OkHttpClient.dropIdleConnections() = connectionPool.evictAll()

/** A reply's timeout unless `start` sets another (contract §9). */
internal const val REPLY_TIMEOUT_MS = 5_000L

/**
 * The shade sends a Reply as a foreground broadcast, which Android calls not responding past 10 s: at most 7 s
 * leaves time for the repost. A button's intent is immutable, so its broadcast is a background one, with 60 s.
 */
internal val REPLY_TIMEOUTS_MS = 1_000L..7_000L

internal fun replyHttp(timeoutMs: Long): OkHttpClient = actionHttp.newBuilder().callTimeout(timeoutMs, TimeUnit.MILLISECONDS).build()

internal fun replyRequest(config: Config, credentials: Credentials, id: String, text: String): Request = rpcRequest(
    config,
    REPLY_FUNCTION,
    JSONObject().put("p_topic", credentials.topic).put("p_secret", credentials.secret).put("p_id", id).put("p_text", text),
)

/** The error an app's reply or action function raises to refuse with a reason the phone shows (contract §9). */
internal const val REFUSED = "RP001"

/** What the server said to a reply or button. [reason]: only for a refusal with [REFUSED]. */
internal data class ReplyAnswer(val sent: Boolean, val reason: String? = null)

/** The message of a [REFUSED] error, or null: any other error's could show the app's internals to the user. */
internal fun refusal(response: Response): String? = try {
    // The first KB only, as failureReason reads it.
    val error = JSONObject(response.peekBody(1024).string())
    (error.opt("message") as? String)?.trim()?.takeIf { error.opt("code") == REFUSED && it.isNotEmpty() }
} catch (e: Exception) {
    null
}

/**
 * Blocking: call it off the main thread. Sent only when the server answered `true`; a wrong
 * pair (`null`), an HTTP error or a timeout is not. Never log the text or the response body.
 */
internal fun sendReply(request: Request, http: OkHttpClient, what: String = "reply"): ReplyAnswer = try {
    http.newCall(request).execute().use { response ->
        val sent = response.isSuccessful && response.body?.string()?.trim() == "true"
        if (!sent) Log.w(TAG, "$what not sent: ${failureReason(response)}")
        ReplyAnswer(sent, if (response.isSuccessful) null else refusal(response))
    }
} catch (e: Exception) {
    Log.w(TAG, "$what not sent: ${e.javaClass.simpleName}")
    http.dropIdleConnections()
    ReplyAnswer(false)
}

/** The SQL function behind the snapshot's action buttons (contract §11). Sent and answered like a reply. */
internal const val ACTION_FUNCTION = "realtime_push_action"

internal fun actionRequest(config: Config, credentials: Credentials, id: String, action: String): Request = rpcRequest(
    config,
    ACTION_FUNCTION,
    JSONObject().put("p_topic", credentials.topic).put("p_secret", credentials.secret).put("p_id", id).put("p_action", action),
)

/** The SQL function behind the "Mark as read" action (contract §10). */
internal const val READ_FUNCTION = "realtime_push_read"

internal fun readRequest(config: Config, credentials: Credentials, id: String): Request = rpcRequest(
    config,
    READ_FUNCTION,
    JSONObject().put("p_topic", credentials.topic).put("p_secret", credentials.secret).put("p_id", id),
)

/** Blocking: call it off the main thread. A failure is only logged; the shade already let it go. */
internal fun sendRead(request: Request) {
    try {
        actionHttp.newCall(request).execute().use { response ->
            if (!response.isSuccessful || response.body?.string()?.trim() != "true") Log.w(TAG, "read not sent: ${failureReason(response)}")
        }
    } catch (e: Exception) {
        Log.w(TAG, "read not sent: ${e.javaClass.simpleName}")
        actionHttp.dropIdleConnections()
    }
}

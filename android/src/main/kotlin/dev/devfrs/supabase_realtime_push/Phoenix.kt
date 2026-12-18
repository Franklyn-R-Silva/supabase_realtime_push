package dev.devfrs.supabase_realtime_push

import android.os.Handler
import android.os.SystemClock
import android.util.Log
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.utf8Size
import org.json.JSONObject
import java.net.URLEncoder
import kotlin.random.Random

/** The Phoenix Channels frames the service needs (contract §2). No Android calls, so the JVM tests reach it. */
internal object Phoenix {
    const val HEARTBEAT_MS = 25_000L
    private val BACKOFF_MS = longArrayOf(1_000, 2_000, 5_000, 10_000, 30_000)

    data class Frame(val topic: String?, val event: String?, val ref: String?, val status: String?)

    /**
     * After a joined session this long, a drop reconnects within [SOON_MS] without growing
     * the backoff: Supabase Cloud closes public connections after at most 24 h.
     */
    const val LONG_SESSION_MS = 60_000L
    private const val SOON_MS = 5_000L

    /** Base delay before reconnect number [attempt] (0-based): 1, 2, 5, 10, 30 s, then 30 s forever. */
    fun backoffMs(attempt: Int): Long = BACKOFF_MS[attempt.coerceIn(0, BACKOFF_MS.size - 1)]

    /**
     * The backoff times a factor between 0.5 and 1.5, or 0 to 5 s after a long session. After a
     * Realtime restart every device drops in the same second, and the server takes only
     * `TENANT_MAX_JOINS_PER_SECOND` (100 by default) joins: without the spread the refused
     * joins come back as synchronized waves. [unit] is uniform in [0, 1).
     */
    fun reconnectDelayMs(attempt: Int, joinedForMs: Long, unit: Double = Random.nextDouble()): Long =
        if (joinedForMs >= LONG_SESSION_MS) (SOON_MS * unit).toLong() else (backoffMs(attempt) * (0.5 + unit)).toLong()

    /** The attempt after a drop: a long session starts over, anything shorter (joined or not) backs off further. */
    fun nextAttempt(attempt: Int, joinedForMs: Long): Int = if (joinedForMs >= LONG_SESSION_MS) 0 else attempt + 1

    /**
     * A snapshot read that failed with this HTTP status may work seconds later: a server error
     * (`57014`, the statement timeout, is a 500), 408 or 429. Any other 4xx (a wrong key, a missing
     * function) will not.
     */
    fun snapshotRetryable(status: Int): Boolean = status >= 500 || status == 408 || status == 429

    /**
     * The wait before snapshot retry number [retry] (0-based): 2, 4, 8 s, spread like
     * [reconnectDelayMs]. A send to the whole fleet makes every screen-on device read in the same
     * second, so the reads that failed would otherwise come back together. [unit] is uniform in [0, 1).
     */
    fun snapshotRetryDelayMs(retry: Int, unit: Double = Random.nextDouble()): Long = ((2_000L shl retry) * (0.5 + unit)).toLong()

    fun websocketUrl(supabaseUrl: String, key: String): String {
        val base = supabaseUrl.trimEnd('/')
            .replaceFirst(Regex("^https://", RegexOption.IGNORE_CASE), "wss://")
            .replaceFirst(Regex("^http://", RegexOption.IGNORE_CASE), "ws://")
        return "$base/realtime/v1/websocket?apikey=${URLEncoder.encode(key, "UTF-8")}&vsn=1.0.0"
    }

    fun channelTopic(deviceTopic: String) = "realtime:push:$deviceTopic"

    /** The legacy anon key is a JWT; the new `sb_publishable_…` keys are not. */
    fun isJwt(key: String): Boolean = key.startsWith("eyJ") && key.split('.').size == 3

    fun join(topic: String, ref: String, key: String, privateChannel: Boolean = false): String {
        val config = JSONObject()
            .put("broadcast", JSONObject().put("self", false))
            .put("presence", JSONObject().put("key", ""))
            .put("private", privateChannel)
        val payload = JSONObject().put("config", config)
        if (isJwt(key)) payload.put("access_token", key)
        return JSONObject()
            .put("topic", topic)
            .put("event", "phx_join")
            .put("payload", payload)
            .put("ref", ref)
            .put("join_ref", ref)
            .toString()
    }

    fun heartbeat(ref: String): String = JSONObject()
        .put("topic", "phoenix")
        .put("event", "heartbeat")
        .put("payload", JSONObject())
        .put("ref", ref)
        .toString()

    /** `null` when [text] is not a JSON object. */
    fun parse(text: String): Frame? {
        val json = try {
            JSONObject(text)
        } catch (e: Exception) {
            return null
        }
        return Frame(
            topic = json.string("topic"),
            event = json.string("event"),
            ref = json.string("ref"),
            status = json.optJSONObject("payload")?.string("status"),
        )
    }

    // optString turns JSON null into the text "null".
    private fun JSONObject.string(key: String): String? = if (isNull(key)) null else optString(key)
}

/**
 * One WebSocket to Realtime, joined to one topic, kept alive with heartbeats.
 *
 * All state lives on [handler]'s thread: OkHttp callbacks are re-posted there, and the
 * [generation] counter drops whatever a replaced socket still delivers. Call it only on
 * that thread.
 */
internal class PhoenixSocket(
    // OkHttpClient in the service; the tests pass a fake that records the frames.
    private val factory: WebSocket.Factory,
    private val handler: Handler,
    private val listener: Listener,
) {
    interface Listener {
        fun onJoined()

        fun onChanged()

        /**
         * The socket closed, the join was refused or a heartbeat went unanswered. [joinedForMs]
         * is how long the channel had been joined (0 if it never was). [refused]: the server said
         * no (HTTP 429, a refused join), which a quick retry will not change. Not called after [disconnect].
         */
        fun onDropped(reason: String, joinedForMs: Long, refused: Boolean = false)
    }

    // Internal: PhoenixTest checks tool/loadtest/phoenix.js has the same. device.js copies this class's logic: change the two together.
    internal companion object {
        const val CHECK_TIMEOUT_MS = 10_000L
        const val JOIN_TIMEOUT_MS = 15_000L

        /**
         * The client's 15 s connect timeout covers only TCP, and OkHttp spends it on each address the host
         * resolves to in turn: a network that drops IPv6 takes 30 s over two IPv6 addresses before IPv4 answers.
         */
        const val OPEN_TIMEOUT_MS = 60_000L
    }

    private var socket: WebSocket? = null
    private var generation = 0
    private var nextRef = 1L
    private var topic: String? = null
    private var accessToken: String = ""
    private var privateChannel = false
    private var joinRef: String? = null
    private var pendingHeartbeat: String? = null
    private var joinedAt = 0L

    var joined = false
        private set

    /** A socket is open or opening, joined or not. */
    val active: Boolean get() = socket != null

    private val beat = object : Runnable {
        override fun run() {
            if (!joined || !sendHeartbeat()) return
            handler.postDelayed(this, Phoenix.HEARTBEAT_MS)
        }
    }

    fun connect(url: String, topic: String, accessToken: String, privateChannel: Boolean = false) {
        closeSocket()
        val current = ++generation
        this.topic = topic
        this.accessToken = accessToken
        this.privateChannel = privateChannel
        socket = factory.newWebSocket(
            // The service connects only once OkHttp parses the saved URL: one 0.1.0 saved unchecked goes to a rejected read.
            Request.Builder().url(url).build(),
            object : WebSocketListener() {
                override fun onOpen(webSocket: WebSocket, response: Response) {
                    handler.post { if (current == generation) join() }
                }

                override fun onMessage(webSocket: WebSocket, text: String) {
                    handler.post { if (current == generation) receive(text) }
                }

                override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                    webSocket.close(1000, null)
                }

                override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                    handler.post { if (current == generation) fail("socket closed ($code)") }
                }

                override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                    val http = response?.code?.let { " HTTP $it" } ?: ""
                    // 429: the project is at its Realtime connection limit.
                    val refused = response?.code == 429
                    handler.post { if (current == generation) fail("socket failed$http: ${t.javaClass.simpleName}", refused) }
                }
            },
        )
        // The client has no read timeout, so a TLS handshake or upgrade that never answers would wait forever,
        // and check() looks only at a joined socket.
        handler.postDelayed({ if (current == generation && !joined && joinRef == null) fail("open unanswered") }, OPEN_TIMEOUT_MS)
    }

    fun disconnect() {
        generation++
        closeSocket()
    }

    /**
     * Sends a heartbeat now and drops the socket if it is not answered in 10 s. While the
     * CPU sleeps the periodic heartbeat stalls and the server may have closed a socket the
     * device still believes is open.
     */
    fun check() {
        if (!joined) return
        // A heartbeat already in flight is the one to wait for: a second one would fail a
        // healthy socket whose reply is simply late.
        if (pendingHeartbeat == null) {
            handler.removeCallbacks(beat)
            if (!sendHeartbeat()) return
            handler.postDelayed(beat, Phoenix.HEARTBEAT_MS)
        }
        val ref = pendingHeartbeat
        val current = generation
        handler.postDelayed({
            if (current == generation && ref != null && pendingHeartbeat == ref) fail("heartbeat unanswered on check")
        }, CHECK_TIMEOUT_MS)
    }

    private fun join() {
        val ref = newRef()
        joinRef = ref
        send(Phoenix.join(topic ?: return, ref, accessToken, privateChannel), "phx_join")
        // An unanswered join would leave the socket open and the channel silent forever.
        val current = generation
        handler.postDelayed({ if (current == generation && joinRef == ref) fail("join unanswered") }, JOIN_TIMEOUT_MS)
    }

    private fun receive(text: String) {
        val frame = Phoenix.parse(text) ?: return
        val ours = frame.topic == topic
        when (frame.event) {
            "phx_reply" -> when (frame.ref ?: return) {
                pendingHeartbeat -> pendingHeartbeat = null
                joinRef -> {
                    joinRef = null
                    if (frame.status != "ok") return fail("join refused (${frame.status})", refused = true)
                    joined = true
                    joinedAt = SystemClock.elapsedRealtime()
                    handler.removeCallbacks(beat)
                    handler.postDelayed(beat, Phoenix.HEARTBEAT_MS)
                    listener.onJoined()
                }
            }
            // Any event name counts, so the server can rename the signal without silencing old clients.
            "broadcast" -> if (ours) {
                // The frame's size as decoded, for doc/measurements.md: one line per signal, like the timing line.
                Log.d(TAG, "bytes changed=${text.utf8Size()}")
                listener.onChanged()
            }
            "phx_error", "phx_close" -> if (ours) fail("channel ended (${frame.event})")
        }
    }

    /** `false` when the previous heartbeat was never answered (the socket is then dropped). */
    private fun sendHeartbeat(): Boolean {
        if (pendingHeartbeat != null) {
            fail("heartbeat unanswered")
            return false
        }
        val ref = newRef()
        pendingHeartbeat = ref
        send(Phoenix.heartbeat(ref), "heartbeat")
        return true
    }

    private fun send(frame: String, event: String) {
        if (socket?.send(frame) != true) Log.w(TAG, "socket refused to send $event")
    }

    private fun fail(reason: String, refused: Boolean = false) {
        if (socket == null) return
        Log.w(TAG, "realtime dropped: $reason")
        val joinedFor = if (joined) SystemClock.elapsedRealtime() - joinedAt else 0L
        generation++
        closeSocket()
        listener.onDropped(reason, joinedFor, refused)
    }

    private fun closeSocket() {
        handler.removeCallbacks(beat)
        joined = false
        joinRef = null
        pendingHeartbeat = null
        socket?.cancel()
        socket = null
    }

    private fun newRef(): String = (nextRef++).toString()
}

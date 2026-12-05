package dev.devfrs.supabase_realtime_push

import android.os.Handler
import android.os.Looper
import okhttp3.Protocol
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.ByteString
import org.json.JSONObject
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import java.io.IOException
import java.net.ProtocolException
import java.time.Duration
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

@RunWith(RobolectricTestRunner::class)
internal class PhoenixSocketTest {
    private val topic = "realtime:push:abc"
    private val looper = shadowOf(Looper.getMainLooper())

    /** Records what [PhoenixSocket] sends; the test plays the server through [listener]. */
    private class FakeSocket(private val request: Request, val listener: WebSocketListener) : WebSocket {
        val sent = mutableListOf<JSONObject>()
        var cancelled = false

        override fun request(): Request = request

        override fun queueSize(): Long = 0

        override fun send(text: String): Boolean = sent.add(JSONObject(text))

        override fun send(bytes: ByteString): Boolean = false

        override fun close(code: Int, reason: String?): Boolean = true

        override fun cancel() {
            cancelled = true
        }

        fun events(): List<String> = sent.map { it.getString("event") }

        fun ref(event: String): String = sent.last { it.getString("event") == event }.getString("ref")

        fun response(code: Int): Response = Response.Builder().request(request).protocol(Protocol.HTTP_1_1).code(code).message("").build()
    }

    private val sockets = mutableListOf<FakeSocket>()
    private val factory = object : WebSocket.Factory {
        override fun newWebSocket(request: Request, listener: WebSocketListener): WebSocket = FakeSocket(request, listener).also { sockets += it }
    }

    private var joins = 0
    private val drops = mutableListOf<Pair<String, Long>>()
    private val refusals = mutableListOf<String>()
    private val socket = PhoenixSocket(
        factory,
        Handler(Looper.getMainLooper()),
        object : PhoenixSocket.Listener {
            override fun onJoined() {
                joins++
            }

            override fun onChanged() = Unit

            override fun onDropped(reason: String, joinedForMs: Long, refused: Boolean) {
                drops += reason to joinedForMs
                if (refused) refusals += reason
            }
        },
    )

    private fun connect(): FakeSocket {
        socket.connect("ws://localhost/realtime/v1/websocket", topic, "key")
        return sockets.last()
    }

    /** Connects and opens the socket, which sends the join. */
    private fun open(): FakeSocket = connect().also {
        it.listener.onOpen(it, it.response(101))
        looper.idle()
    }

    private fun joined(): FakeSocket = open().also { it.receive(reply(it.ref("phx_join"), "ok")) }

    /** Delivers [text] as the server would, then runs what it posted. */
    private fun FakeSocket.receive(text: String) {
        listener.onMessage(this, text)
        looper.idle()
    }

    private fun reply(ref: String, status: String, topic: String = this.topic) =
        """{"topic":"$topic","event":"phx_reply","payload":{"status":"$status","response":{}},"ref":"$ref"}"""

    private fun close(topic: String) = """{"topic":"$topic","event":"phx_close","payload":{},"ref":null}"""

    private fun idleFor(ms: Long) = looper.idleFor(Duration.ofMillis(ms))

    @Test
    fun onOpenItJoinsAndAnOkReplyCallsOnJoinedOnce() {
        val server = open()
        assertEquals(listOf("phx_join"), server.events())
        assertEquals(topic, server.sent.single().getString("topic"))

        server.receive(reply(server.ref("phx_join"), "ok"))
        server.receive(reply(server.ref("phx_join"), "ok"))

        assertEquals(1, joins)
        assertTrue(socket.joined)
        assertTrue(drops.isEmpty())
    }

    @Test
    fun theJoinIsPrivateOnlyWhenConnectSaysSo() {
        val isPrivate = { server: FakeSocket -> server.sent.single().getJSONObject("payload").getJSONObject("config").getBoolean("private") }
        assertFalse(isPrivate(open()))

        socket.connect("ws://localhost/realtime/v1/websocket", topic, "key", privateChannel = true)
        val server = sockets.last()
        server.listener.onOpen(server, server.response(101))
        looper.idle()

        assertTrue(isPrivate(server))
    }

    @Test
    fun aRefusedJoinDropsAndCancelsTheSocket() {
        val server = open()

        server.receive(reply(server.ref("phx_join"), "error"))

        assertEquals(listOf("join refused (error)" to 0L), drops)
        assertEquals(listOf("join refused (error)"), refusals)
        assertTrue(server.cancelled)
        assertFalse(socket.active)
        assertEquals(0, joins)
    }

    @Test
    fun aJoinUnansweredFor15SecondsDrops() {
        open()

        idleFor(14_999)
        assertTrue(drops.isEmpty())
        idleFor(1)

        assertEquals(listOf("join unanswered" to 0L), drops)
        assertTrue(refusals.isEmpty())
    }

    @Test
    fun aSocketThatNeverOpensDropsAfter60Seconds() {
        // TCP connected, then a TLS handshake or an upgrade that never answers: the socket client has no read timeout.
        val server = connect()

        // Not sooner: two unreachable IPv6 addresses take 30 s of connect timeouts before IPv4 opens.
        idleFor(59_999)
        assertTrue(drops.isEmpty())
        idleFor(60_000)

        assertEquals(listOf("open unanswered" to 0L), drops)
        assertTrue(server.cancelled)
        assertFalse(socket.active)
        assertTrue(refusals.isEmpty())
    }

    @Test
    fun anHttp429IsARefusalAndAnotherStatusIsNot() {
        for (code in listOf(429, 503)) {
            val server = connect()
            server.listener.onFailure(server, ProtocolException("Expected HTTP 101 response but was '$code'"), server.response(code))
            looper.idle()
        }

        assertEquals(listOf("socket failed HTTP 429: ProtocolException", "socket failed HTTP 503: ProtocolException"), drops.map { it.first })
        assertEquals(listOf("socket failed HTTP 429: ProtocolException"), refusals)
    }

    @Test
    fun aHeartbeatStillUnansweredWhenTheNextIsDueDropsTheSocket() {
        val server = joined()

        idleFor(Phoenix.HEARTBEAT_MS)
        server.receive(reply(server.ref("heartbeat"), "ok", topic = "phoenix"))
        idleFor(Phoenix.HEARTBEAT_MS)
        // The first was answered: still joined, a second heartbeat went out.
        assertTrue(socket.joined)
        assertEquals(2, server.events().count { it == "heartbeat" })

        idleFor(Phoenix.HEARTBEAT_MS)

        assertEquals(listOf("heartbeat unanswered" to 3 * Phoenix.HEARTBEAT_MS), drops)
        assertTrue(server.cancelled)
    }

    @Test
    fun aCheckWhileAHeartbeatIsPendingSendsNoSecondOne() {
        val server = joined()
        idleFor(Phoenix.HEARTBEAT_MS)

        socket.check()
        looper.idle()

        assertEquals(1, server.events().count { it == "heartbeat" })
        // It still waits 10 s for the pending one.
        idleFor(10_000)
        assertEquals(listOf("heartbeat unanswered on check"), drops.map { it.first })
    }

    @Test
    fun aCloseOnAnotherTopicIsIgnoredAndOnOursDrops() {
        val server = joined()

        server.receive(close("realtime:push:other"))
        assertTrue(socket.joined)
        assertTrue(drops.isEmpty())

        server.receive(close(topic))
        assertEquals(listOf("channel ended (phx_close)"), drops.map { it.first })
        assertFalse(socket.active)
    }

    @Test
    fun aReplacedSocketIsIgnoredAndDisconnectNeverDrops() {
        val old = open()
        val current = open()
        assertTrue(old.cancelled)

        old.receive(close(topic))
        old.listener.onFailure(old, IOException("Canceled"), null)
        looper.idle()
        assertTrue(drops.isEmpty())
        assertTrue(socket.active)

        current.receive(reply(current.ref("phx_join"), "ok"))
        socket.disconnect()
        current.listener.onFailure(current, IOException("Canceled"), null)
        idleFor(60_000)

        assertEquals(1, joins)
        assertTrue(current.cancelled)
        assertFalse(socket.active)
        assertTrue(drops.isEmpty())
    }
}

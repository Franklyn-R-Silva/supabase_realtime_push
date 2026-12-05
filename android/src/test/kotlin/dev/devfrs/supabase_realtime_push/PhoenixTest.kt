package dev.devfrs.supabase_realtime_push

import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlin.test.fail

internal class PhoenixTest {
    // A fake token ({"alg":"HS256"}.{"role":"anon"}."signature"), joined at run time so it is never a literal.
    private val jwt = listOf("eyJhbGciOiJIUzI1NiJ9", "eyJyb2xlIjoiYW5vbiJ9", "c2lnbmF0dXJl").joinToString(".")

    @Test
    fun joinFrameMatchesTheContract() {
        val frame = JSONObject(Phoenix.join("realtime:push:abc", "7", jwt))

        assertEquals("realtime:push:abc", frame.getString("topic"))
        assertEquals("phx_join", frame.getString("event"))
        assertEquals("7", frame.getString("ref"))
        assertEquals("7", frame.getString("join_ref"))
        val payload = frame.getJSONObject("payload")
        assertEquals(jwt, payload.getString("access_token"))
        val config = payload.getJSONObject("config")
        assertFalse(config.getJSONObject("broadcast").getBoolean("self"))
        assertEquals("", config.getJSONObject("presence").getString("key"))
        assertFalse(config.getBoolean("private"))
    }

    @Test
    fun joinAsksForAPrivateChannelWhenTold() {
        val config = JSONObject(Phoenix.join("realtime:push:abc", "1", "sb_publishable_abc123", privateChannel = true))
            .getJSONObject("payload").getJSONObject("config")

        assertTrue(config.getBoolean("private"))
    }

    @Test
    fun joinLeavesAccessTokenOutForAPublishableKey() {
        val payload = JSONObject(Phoenix.join("realtime:push:abc", "1", "sb_publishable_abc123")).getJSONObject("payload")

        assertFalse(payload.has("access_token"))
        assertTrue(payload.has("config"))
    }

    @Test
    fun onlyThreePartEyJKeysAreJwts() {
        assertTrue(Phoenix.isJwt(jwt))
        assertFalse(Phoenix.isJwt("sb_publishable_abc123"))
        assertFalse(Phoenix.isJwt("eyJonly.two"))
    }

    @Test
    fun heartbeatFrameGoesToThePhoenixTopic() {
        val frame = JSONObject(Phoenix.heartbeat("3"))

        assertEquals("phoenix", frame.getString("topic"))
        assertEquals("heartbeat", frame.getString("event"))
        assertEquals("3", frame.getString("ref"))
        assertEquals(0, frame.getJSONObject("payload").length())
    }

    @Test
    fun parsesAReply() {
        val frame = Phoenix.parse("""{"topic":"realtime:push:abc","event":"phx_reply","payload":{"status":"ok","response":{}},"ref":"1"}""")

        assertEquals(Phoenix.Frame("realtime:push:abc", "phx_reply", "1", "ok"), frame)
    }

    @Test
    fun parsesABroadcastWithANullRef() {
        val frame = Phoenix.parse("""{"topic":"realtime:push:abc","event":"broadcast","payload":{"event":"changed","payload":{}},"ref":null}""")

        assertEquals("broadcast", frame?.event)
        assertNull(frame?.ref)
        assertNull(frame?.status)
    }

    @Test
    fun ignoresWhatIsNotAJsonObject() {
        assertNull(Phoenix.parse("not json"))
        assertNull(Phoenix.parse("[1,2]"))
    }

    @Test
    fun buildsTheWebsocketUrl() {
        assertEquals(
            "wss://xyz.supabase.co/realtime/v1/websocket?apikey=sb_publishable_k&vsn=1.0.0",
            Phoenix.websocketUrl("https://xyz.supabase.co/", "sb_publishable_k"),
        )
        assertEquals(
            "ws://10.0.2.2:54321/realtime/v1/websocket?apikey=a%2Bb%3D&vsn=1.0.0",
            Phoenix.websocketUrl("HTTP://10.0.2.2:54321", "a+b="),
        )
    }

    @Test
    fun backoffFollowsTheContractThenStaysAt30Seconds() {
        assertEquals(listOf(1_000L, 2_000L, 5_000L, 10_000L, 30_000L, 30_000L, 30_000L), (0..6).map(Phoenix::backoffMs))
    }

    @Test
    fun backoffIsSpreadBetweenHalfAndOneAndAHalfTimes() {
        val almostOne = Math.nextDown(1.0)
        for (attempt in 0..6) {
            val base = Phoenix.backoffMs(attempt)
            assertEquals(base / 2, Phoenix.reconnectDelayMs(attempt, joinedForMs = 0L, unit = 0.0))
            assertEquals(base, Phoenix.reconnectDelayMs(attempt, joinedForMs = 5_000L, unit = 0.5))
            assertTrue(Phoenix.reconnectDelayMs(attempt, joinedForMs = 0L, unit = almostOne) <= base * 3 / 2)
        }
    }

    @Test
    fun sessionsThatDropSoonAfterJoiningStillBackOff() {
        var attempt = 0
        val delays = (1..6).map { Phoenix.backoffMs(attempt).also { attempt = Phoenix.nextAttempt(attempt, joinedForMs = 5_000L) } }

        assertEquals(listOf(1_000L, 2_000L, 5_000L, 10_000L, 30_000L, 30_000L), delays)
        assertEquals(0, Phoenix.nextAttempt(attempt, joinedForMs = Phoenix.LONG_SESSION_MS))
    }

    @Test
    fun aDropAfterALongSessionReconnectsWithinFiveSeconds() {
        val day = 24 * 3_600_000L
        assertEquals(0L, Phoenix.reconnectDelayMs(attempt = 4, joinedForMs = day, unit = 0.0))
        assertTrue(Phoenix.reconnectDelayMs(attempt = 4, joinedForMs = day, unit = Math.nextDown(1.0)) <= 5_000L)
    }

    @Test
    fun aSnapshotReadIsRetriedForServerErrors408And429Only() {
        listOf(500, 502, 503, 504, 408, 429).forEach { assertTrue(Phoenix.snapshotRetryable(it), "$it") }
        listOf(400, 401, 403, 404, 406, 409, 413).forEach { assertFalse(Phoenix.snapshotRetryable(it), "$it") }
    }

    @Test
    fun snapshotRetriesWaitAbout2_4And8SecondsSpreadLikeReconnects() {
        val almostOne = Math.nextDown(1.0)
        for ((retry, base) in listOf(2_000L, 4_000L, 8_000L).withIndex()) {
            assertEquals(base / 2, Phoenix.snapshotRetryDelayMs(retry, unit = 0.0))
            assertEquals(base, Phoenix.snapshotRetryDelayMs(retry, unit = 0.5))
            assertTrue(Phoenix.snapshotRetryDelayMs(retry, unit = almostOne) <= base * 3 / 2)
        }
    }

    @Test
    fun theDefaultRandomStaysInBounds() {
        repeat(1_000) {
            assertTrue(Phoenix.reconnectDelayMs(attempt = 4, joinedForMs = 0L) in 15_000L..45_000L)
            assertTrue(Phoenix.reconnectDelayMs(attempt = 0, joinedForMs = Phoenix.LONG_SESSION_MS) in 0L..5_000L)
        }
    }

    @Test
    fun theLoadTestSendsTheseFramesAndWaitsTheseDelays() {
        // tool/loadtest/phoenix.js, the load test's copy of Phoenix, is checked against the same file.
        val cases = JSONObject(File("../tool/loadtest/phoenix_cases.json").readText())
        for (name in cases.keys()) {
            val list = cases.getJSONArray(name)
            for (i in 0 until list.length()) {
                val args = list.getJSONArray(i).getJSONArray(0)
                val actual: Any? = when (name) {
                    "HEARTBEAT_MS" -> Phoenix.HEARTBEAT_MS
                    "OPEN_TIMEOUT_MS" -> PhoenixSocket.OPEN_TIMEOUT_MS
                    "JOIN_TIMEOUT_MS" -> PhoenixSocket.JOIN_TIMEOUT_MS
                    "CHECK_TIMEOUT_MS" -> PhoenixSocket.CHECK_TIMEOUT_MS
                    "WATCH_INTERVAL_MS" -> RealtimePushService.WATCH_INTERVAL_MS
                    "REFUSALS_BEFORE_WAIT" -> RealtimePushService.REFUSALS_BEFORE_WAIT
                    "SNAPSHOT_RETRIES" -> RealtimePushService.SNAPSHOT_RETRIES
                    "backoffMs" -> Phoenix.backoffMs(args.getInt(0))
                    "reconnectDelayMs" -> Phoenix.reconnectDelayMs(args.getInt(0), args.getLong(1), args.getDouble(2))
                    "nextAttempt" -> Phoenix.nextAttempt(args.getInt(0), args.getLong(1))
                    "snapshotRetryable" -> Phoenix.snapshotRetryable(args.getInt(0))
                    "snapshotRetryDelayMs" -> Phoenix.snapshotRetryDelayMs(args.getInt(0), args.getDouble(1))
                    "websocketUrl" -> Phoenix.websocketUrl(args.getString(0), args.getString(1))
                    "channelTopic" -> Phoenix.channelTopic(args.getString(0))
                    "isJwt" -> Phoenix.isJwt(args.getString(0))
                    "join" -> JSONObject(Phoenix.join(args.getString(0), args.getString(1), args.getString(2), args.optBoolean(3)))
                    "heartbeat" -> JSONObject(Phoenix.heartbeat(args.getString(0)))
                    "parse" -> Phoenix.parse(args.getString(0))?.let { f ->
                        JSONArray(listOf(f.topic, f.event, f.ref, f.status).map { it ?: JSONObject.NULL })
                    }
                    else -> fail("phoenix_cases.json: Phoenix has no $name")
                }
                val expected = list.getJSONArray(i).get(1)
                assertTrue(same(expected, actual ?: JSONObject.NULL), "$name$args is $actual, not $expected")
            }
        }
    }

    // JSONObject.similar is not in Android's org.json.
    private fun same(a: Any?, b: Any?): Boolean = when {
        a is JSONObject && b is JSONObject -> a.length() == b.length() && a.keys().asSequence().all { b.has(it) && same(a.get(it), b.get(it)) }
        a is JSONArray && b is JSONArray -> a.length() == b.length() && (0 until a.length()).all { same(a.get(it), b.get(it)) }
        a is Number && b is Number -> a.toDouble() == b.toDouble()
        else -> a == b
    }
}

package dev.devfrs.supabase_realtime_push

import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import okio.Buffer
import org.json.JSONObject
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.shadows.ShadowLog
import kotlin.test.assertEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** Robolectric for `sendReply`, which logs through `android.util.Log`. */
@RunWith(RobolectricTestRunner::class)
internal class ReplyTest {
    private val config = Config(
        supabaseUrl = "https://xyz.supabase.co/",
        publishableKey = "sb_publishable_abc",
        snapshotFunction = "my_snapshot",
        channelName = "Messages",
        connectedTitle = "Connected",
        connectedText = "Waiting",
        smallIcon = null,
    )
    private val credentials = Credentials("t".repeat(43), "s".repeat(43))

    @Test
    fun theReplyGoesToItsOwnFunctionWithThePairAndNoBearer() {
        val request = replyRequest(config, credentials, "chat:42", "See you at 3 \"ok\"")

        assertEquals("POST", request.method)
        // Not the configurable snapshot function: replies always go to realtime_push_reply.
        assertEquals("https://xyz.supabase.co/rest/v1/rpc/realtime_push_reply", request.url.toString())
        assertEquals("sb_publishable_abc", request.header("apikey"))
        assertNull(request.header("Authorization"))
        assertEquals("public", request.header("Content-Profile"))
        assertEquals("application/json; charset=utf-8", request.body!!.contentType().toString())

        val body = JSONObject(Buffer().also { request.body!!.writeTo(it) }.readUtf8())
        assertEquals(setOf("p_topic", "p_secret", "p_id", "p_text"), body.keys().asSequence().toSet())
        assertEquals(credentials.topic, body.getString("p_topic"))
        assertEquals(credentials.secret, body.getString("p_secret"))
        assertEquals("chat:42", body.getString("p_id"))
        assertEquals("See you at 3 \"ok\"", body.getString("p_text"))
    }

    /** Answers the reply with [code] and [body], without a network. */
    private fun answering(code: Int, body: String) = OkHttpClient.Builder().addInterceptor { chain ->
        Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1).code(code).message("")
            .body(body.toResponseBody()).build()
    }.build()

    @Test
    fun sentOnlyWhenTheServerAnswersTrue() {
        val request = replyRequest(config, credentials, "chat:42", "hi")

        assertEquals(ReplyAnswer(true), sendReply(request, answering(200, "true")))
        assertEquals(ReplyAnswer(false), sendReply(request, answering(200, "null")))
    }

    @Test
    fun aRefusedReplyLogsTheStatusAndTheErrorCodeButNeverTheMessageOrTheText() {
        val error = """{"code":"42501","details":null,"hint":null,"message":"not a member"}"""

        // Nor shows it: only a refusal with RP001 has a reason for the user.
        assertEquals(ReplyAnswer(false), sendReply(replyRequest(config, credentials, "chat:42", "See you at 3"), answering(401, error)))

        assertEquals(listOf("reply not sent: HTTP 401 (42501)"), ShadowLog.getLogsForTag(TAG).map { it.msg })
    }

    @Test
    fun aRefusalWithRP001CarriesItsMessageAsTheReasonButNeverLogsIt() {
        val request = replyRequest(config, credentials, "chat:42", "See you at 3")
        fun answer(body: String) = sendReply(request, answering(400, body))

        assertEquals(
            ReplyAnswer(false, "Wait a minute"),
            answer("""{"code":"RP001","details":null,"hint":null,"message":" Wait a minute "}"""),
        )
        // Without a message, or not JSON (a gateway's error page): "Not sent" alone.
        assertEquals(ReplyAnswer(false), answer("""{"code":"RP001","message":null}"""))
        assertEquals(ReplyAnswer(false), answer("""{"code":"RP001","message":"  "}"""))
        assertEquals(ReplyAnswer(false), answer("<html>Bad Gateway</html>"))

        assertTrue(ShadowLog.getLogsForTag(TAG).none { "Wait" in it.msg })
    }

    @Test
    fun anActionGoesToItsOwnFunctionWithThePairTheIdAndTheAction() {
        val request = actionRequest(config, credentials, "leave:7", "approve")

        assertEquals("POST", request.method)
        assertEquals("https://xyz.supabase.co/rest/v1/rpc/realtime_push_action", request.url.toString())
        assertEquals("sb_publishable_abc", request.header("apikey"))
        assertNull(request.header("Authorization"))
        assertEquals("public", request.header("Content-Profile"))

        val body = JSONObject(Buffer().also { request.body!!.writeTo(it) }.readUtf8())
        assertEquals(setOf("p_topic", "p_secret", "p_id", "p_action"), body.keys().asSequence().toSet())
        assertEquals(credentials.topic, body.getString("p_topic"))
        assertEquals(credentials.secret, body.getString("p_secret"))
        assertEquals("leave:7", body.getString("p_id"))
        assertEquals("approve", body.getString("p_action"))
    }

    @Test
    fun aRefusedActionLogsAsAnAction() {
        val error = """{"code":"22023","message":"realtime_push_action: not an action the snapshot offers"}"""

        assertEquals(ReplyAnswer(false), sendReply(actionRequest(config, credentials, "leave:7", "approve"), answering(400, error), what = "action"))

        assertEquals(listOf("action not sent: HTTP 400 (22023)"), ShadowLog.getLogsForTag(TAG).map { it.msg })
    }

    @Test
    fun markAsReadGoesToItsOwnFunctionWithThePairAndNoBearer() {
        val request = readRequest(config, credentials, "chat:42")

        assertEquals("POST", request.method)
        assertEquals("https://xyz.supabase.co/rest/v1/rpc/realtime_push_read", request.url.toString())
        assertEquals("sb_publishable_abc", request.header("apikey"))
        assertNull(request.header("Authorization"))

        val body = JSONObject(Buffer().also { request.body!!.writeTo(it) }.readUtf8())
        assertEquals(setOf("p_topic", "p_secret", "p_id"), body.keys().asSequence().toSet())
        assertEquals(credentials.topic, body.getString("p_topic"))
        assertEquals(credentials.secret, body.getString("p_secret"))
        assertEquals("chat:42", body.getString("p_id"))
    }
}

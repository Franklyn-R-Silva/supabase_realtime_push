package dev.devfrs.supabase_realtime_push

import okhttp3.Headers
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Request
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.json.JSONException
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.net.ServerSocket
import java.net.SocketTimeoutException
import java.net.UnknownHostException
import java.util.Date
import java.util.zip.GZIPOutputStream
import kotlin.concurrent.thread
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

internal class SnapshotTest {
    private fun response(code: Int, body: String, request: Request = Request.Builder().url("https://x.supabase.co/rest/v1/rpc/snap").build()) =
        Response.Builder().request(request).protocol(Protocol.HTTP_1_1).code(code).message("").body(body.toResponseBody()).build()

    @Test
    fun aFailedSnapshotGivesTheStatusAndTheErrorCodeButNeverTheMessage() {
        val error = """{"code":"42P01","details":null,"hint":null,"message":"relation \"realtime_push_notifications\" does not exist"}"""
        val client = OkHttpClient.Builder().addInterceptor { chain -> response(404, error, chain.request()) }.build()
        val config = Config("https://x.supabase.co", "key", "snap", "Messages", "Connected", "Waiting", null)

        val result = fetchSnapshot(client, config, Credentials("t".repeat(43), "s".repeat(43)))

        assertEquals(SnapshotResult.Failed("HTTP 404 (42P01)"), result)
    }

    @Test
    fun theFailureReasonTakesOnlyACodeShapedCodeFromAnErrorBody() {
        assertEquals(
            "HTTP 404 (PGRST202)",
            failureReason(response(404, """{"hint":"Perhaps you meant x","details":"Searched for y","code":"PGRST202","message":"Could not find z"}""")),
        )
        // The gateway's own errors have no code.
        assertEquals("HTTP 401", failureReason(response(401, """{"message":"Invalid API key"}""")))
        assertEquals("HTTP 502", failureReason(response(502, "<html>Bad gateway</html>")))
        assertEquals("HTTP 400", failureReason(response(400, """{"code":"not a code","message":"x"}""")))
        assertEquals("HTTP 400", failureReason(response(400, """{"message":"see \"code\":\"ABCDE\""}""")))
        // Past the first KB nothing is read.
        assertEquals("HTTP 500", failureReason(response(500, " ".repeat(2048) + """{"code":"57014"}""")))
        // A successful body is the user's data: never read.
        assertEquals("HTTP 200", failureReason(response(200, """{"notifications":[{"data":{"code":"ABCDE"}}]}""")))
    }

    @Test
    fun aNetworkErrorATimeoutOrAServerErrorMayBeRetriedAnythingElseNot() {
        val config = Config("https://x.supabase.co", "key", "snap", "Messages", "Connected", "Waiting", null)
        fun failed(answer: (Request) -> Response) =
            fetchSnapshot(OkHttpClient.Builder().addInterceptor { answer(it.request()) }.build(), config, Credentials("t", "s")) as SnapshotResult.Failed

        assertEquals(SnapshotResult.Failed("UnknownHostException", retry = true), failed { throw UnknownHostException() })
        assertEquals(SnapshotResult.Failed("SocketTimeoutException", retry = true), failed { throw SocketTimeoutException() })
        assertEquals(SnapshotResult.Failed("HTTP 500 (57014)", retry = true), failed { response(500, """{"code":"57014"}""", it) })
        assertEquals(SnapshotResult.Failed("HTTP 429", retry = true), failed { response(429, "", it) })
        assertEquals(SnapshotResult.Failed("HTTP 404 (PGRST202)", retry = false), failed { response(404, """{"code":"PGRST202"}""", it) })
        assertFalse(failed { response(200, "<html>", it) }.retry)
    }

    @Test
    fun parsesTheContractExample() {
        val snapshot = parseSnapshot(
            """
            {
              "badge": 2,
              "notifications": [
                {"id": "chat:42", "revision": 1017, "title": "Ana", "body": "See you at 3", "silent": false, "reply": true, "group": "chats", "data": {"route": "/chat/42"}}
              ]
            }
            """,
        )

        assertEquals(2, snapshot?.badge)
        val n = snapshot!!.notifications.single()
        assertEquals("chat:42", n.id)
        assertEquals(1017L, n.revision)
        assertEquals("Ana", n.title)
        assertEquals("See you at 3", n.body)
        assertEquals(false, n.silent)
        assertEquals(true, n.reply)
        assertEquals("chats", n.group)
        assertEquals("/chat/42", JSONObject(n.data!!).getString("route"))
    }

    @Test
    fun replyIsOfferedOnlyForATrueBoolean() {
        val snapshot = parseSnapshot(
            """
            {"notifications": [
              {"id": "yes", "revision": 1, "title": "T", "reply": true},
              {"id": "missing", "revision": 1, "title": "T"},
              {"id": "no", "revision": 1, "title": "T", "reply": false},
              {"id": "text", "revision": 1, "title": "T", "reply": "true"},
              {"id": "null", "revision": 1, "title": "T", "reply": null}
            ]}
            """,
        )!!

        assertEquals(listOf("yes"), snapshot.notifications.filter { it.reply }.map { it.id })
    }

    @Test
    fun markAsReadIsOfferedOnlyForATrueBoolean() {
        val snapshot = parseSnapshot(
            """
            {"notifications": [
              {"id": "yes", "revision": 1, "title": "T", "markRead": true},
              {"id": "missing", "revision": 1, "title": "T"},
              {"id": "no", "revision": 1, "title": "T", "markRead": false},
              {"id": "text", "revision": 1, "title": "T", "markRead": "true"},
              {"id": "null", "revision": 1, "title": "T", "markRead": null}
            ]}
            """,
        )!!

        assertEquals(listOf("yes"), snapshot.notifications.filter { it.markRead }.map { it.id })
    }

    @Test
    fun keepsTheFirst3ActionsWithANonEmptyStringIdAndTitle() {
        val snapshot = parseSnapshot(
            """
            {"notifications": [
              {"id": "req", "revision": 1, "title": "T", "actions": [
                {"id": "approve", "title": "Approve"},
                {"id": "approve", "title": "Approve again"},
                {"id": "", "title": "Empty id"},
                {"id": "untitled", "title": ""},
                {"id": 3, "title": "A number"},
                {"title": "No id"},
                "decline",
                {"id": "decline", "title": "Decline"},
                {"id": "ask", "title": "Ask"},
                {"id": "fourth", "title": "Fourth"}
              ]},
              {"id": "object", "revision": 1, "title": "T", "actions": {"id": "approve", "title": "Approve"}},
              {"id": "none", "revision": 1, "title": "T"}
            ]}
            """,
        )!!

        assertEquals(
            listOf(SnapshotAction("approve", "Approve"), SnapshotAction("decline", "Decline"), SnapshotAction("ask", "Ask")),
            snapshot.notifications[0].actions,
        )
        assertEquals(emptyList<SnapshotAction>(), snapshot.notifications[1].actions)
        assertEquals(emptyList<SnapshotAction>(), snapshot.notifications[2].actions)
    }

    @Test
    fun readsTheChannelAndOnlyAnHttpsLargeIcon() {
        val snapshot = parseSnapshot(
            """
            {"notifications": [
              {"id": "a", "revision": 1, "title": "T", "channel": "offers", "largeIcon": "https://x/a.png"},
              {"id": "b", "revision": 1, "title": "T", "channel": 7, "largeIcon": "http://x/a.png"},
              {"id": "c", "revision": 1, "title": "T", "largeIcon": "file:///sdcard/a.png"},
              {"id": "d", "revision": 1, "title": "T", "largeIcon": "https://192.168.1.10/a.png"}
            ]}
            """,
        )!!

        assertEquals(listOf("offers", null, null, null), snapshot.notifications.map { it.channel })
        assertEquals(listOf("https://x/a.png", null, null, null), snapshot.notifications.map { it.largeIcon })
    }

    @Test
    fun readsOnlyAnHttpsImageOnAPublicHost() {
        val snapshot = parseSnapshot(
            """
            {"notifications": [
              {"id": "a", "revision": 1, "title": "T", "image": "https://x/map.png"},
              {"id": "b", "revision": 1, "title": "T", "image": "http://x/map.png"},
              {"id": "c", "revision": 1, "title": "T", "image": "https://10.0.0.1/map.png"},
              {"id": "d", "revision": 1, "title": "T", "image": "https://[::1]/map.png"},
              {"id": "e", "revision": 1, "title": "T", "image": 7},
              {"id": "f", "revision": 1, "title": "T"}
            ]}
            """,
        )!!

        assertEquals(listOf("https://x/map.png", null, null, null, null, null), snapshot.notifications.map { it.image })
    }

    @Test
    fun aLargeIconOnAPrivateLoopbackOrLinkLocalAddressIsSkipped() {
        listOf(
            "10.0.0.1", "172.16.0.1", "192.168.1.10", "127.0.0.1", "169.254.169.254", "0.0.0.0",
            "[::1]", "[fe80::1]", "[fd00::1]", "[::ffff:192.168.1.10]",
        ).forEach { assertTrue(isPrivateIpHost("https://$it/a.png"), it) }
        listOf("x.supabase.co", "8.8.8.8", "172.32.0.1", "[2001:db8::1]", "10.0.0.1.example.com")
            .forEach { assertFalse(isPrivateIpHost("https://$it/a.png"), it) }
    }

    @Test
    fun readsTheTimeOnlyFromANumber() {
        val snapshot = parseSnapshot(
            """
            {"notifications": [
              {"id": "a", "revision": 1, "title": "T", "time": 1796050800000},
              {"id": "b", "revision": 1, "title": "T", "time": "1796050800000"},
              {"id": "c", "revision": 1, "title": "T"}
            ]}
            """,
        )!!

        assertEquals(listOf(1796050800000L, null, null), snapshot.notifications.map { it.time })
    }

    @Test
    fun readsExpiresAtOnlyFromANumber() {
        val snapshot = parseSnapshot(
            """
            {"notifications": [
              {"id": "a", "revision": 1, "title": "T", "expiresAt": 1796054400000},
              {"id": "b", "revision": 1, "title": "T", "expiresAt": "1796054400000"},
              {"id": "c", "revision": 1, "title": "T", "expiresAt": null},
              {"id": "d", "revision": 1, "title": "T"}
            ]}
            """,
        )!!

        assertEquals(listOf(1796054400000L, null, null, null), snapshot.notifications.map { it.expiresAt })
    }

    @Test
    fun readsTheLockScreenAndAnyOtherValueHidesIt() {
        val snapshot = parseSnapshot(
            """
            {"notifications": [
              {"id": "a", "revision": 1, "title": "T", "lockScreen": "hidden"},
              {"id": "b", "revision": 1, "title": "T", "lockScreen": "redacted", "publicTitle": "New message"},
              {"id": "c", "revision": 1, "title": "T", "lockScreen": "redacted"},
              {"id": "d", "revision": 1, "title": "T", "lockScreen": "Redacted"},
              {"id": "e", "revision": 1, "title": "T", "lockScreen": true},
              {"id": "f", "revision": 1, "title": "T", "lockScreen": null},
              {"id": "g", "revision": 1, "title": "T"}
            ]}
            """,
        )!!

        assertEquals(listOf("hidden", "redacted", "redacted", "hidden", "hidden", null, null), snapshot.notifications.map { it.lockScreen })
        assertEquals(listOf(null, "New message", null, null, null, null, null), snapshot.notifications.map { it.publicTitle })
    }

    @Test
    fun readsAProgressOfWholeNumbersInRangeOrIndeterminateAndIgnoresAnyOther() {
        val snapshot = parseSnapshot(
            """
            {"notifications": [
              {"id": "a", "revision": 1, "title": "T", "progress": {"value": 3, "max": 5}},
              {"id": "b", "revision": 1, "title": "T", "progress": {"value": 0, "max": 5}},
              {"id": "c", "revision": 1, "title": "T", "progress": {"value": 5, "max": 5}},
              {"id": "d", "revision": 1, "title": "T", "progress": {"indeterminate": true, "value": "x"}},
              {"id": "e", "revision": 1, "title": "T", "progress": {"value": 6, "max": 5}},
              {"id": "f", "revision": 1, "title": "T", "progress": {"value": -1, "max": 5}},
              {"id": "g", "revision": 1, "title": "T", "progress": {"value": 0, "max": 0}},
              {"id": "h", "revision": 1, "title": "T", "progress": {"value": 1.5, "max": 5}},
              {"id": "i", "revision": 1, "title": "T", "progress": {"value": 3.0, "max": 5}},
              {"id": "j", "revision": 1, "title": "T", "progress": {"value": "3", "max": 5}},
              {"id": "k", "revision": 1, "title": "T", "progress": {"value": 1, "max": 2147483648}},
              {"id": "l", "revision": 1, "title": "T", "progress": {"value": 3}},
              {"id": "m", "revision": 1, "title": "T", "progress": {"indeterminate": "true"}},
              {"id": "n", "revision": 1, "title": "T", "progress": [3, 5]},
              {"id": "o", "revision": 1, "title": "T", "progress": null},
              {"id": "p", "revision": 1, "title": "T"}
            ]}
            """,
        )!!

        assertEquals(
            listOf(Progress(3, 5), Progress(0, 5), Progress(5, 5), Progress(0, 0, indeterminate = true)) + List(12) { null },
            snapshot.notifications.map { it.progress },
        )
    }

    @Test
    fun ongoingOnlyForATrueBoolean() {
        val snapshot = parseSnapshot(
            """
            {"notifications": [
              {"id": "yes", "revision": 1, "title": "T", "ongoing": true},
              {"id": "missing", "revision": 1, "title": "T"},
              {"id": "text", "revision": 1, "title": "T", "ongoing": "true"},
              {"id": "null", "revision": 1, "title": "T", "ongoing": null}
            ]}
            """,
        )!!

        assertEquals(listOf("yes"), snapshot.notifications.filter { it.ongoing }.map { it.id })
    }

    @Test
    fun readsOnlyANonEmptyStringSenderAndConversationTitle() {
        val snapshot = parseSnapshot(
            """
            {"notifications": [
              {"id": "group", "revision": 1, "title": "Team", "sender": "Ana", "conversationTitle": "Team"},
              {"id": "empty", "revision": 1, "title": "T", "sender": "", "conversationTitle": ""},
              {"id": "other", "revision": 1, "title": "T", "sender": 7, "conversationTitle": true},
              {"id": "missing", "revision": 1, "title": "T"}
            ]}
            """,
        )!!

        assertEquals(
            listOf("Ana" to "Team", null to null, null to null, null to null),
            snapshot.notifications.map { it.sender to it.conversationTitle },
        )
    }

    @Test
    fun aConversationHasNoImageToDownload() {
        val snapshot = parseSnapshot(
            """
            {"notifications": [
              {"id": "chat", "revision": 1, "title": "T", "sender": "Ana", "image": "https://x/photo.png"},
              {"id": "order", "revision": 1, "title": "T", "sender": "", "image": "https://x/photo.png"}
            ]}
            """,
        )!!

        assertEquals(listOf(null, "https://x/photo.png"), snapshot.notifications.map { it.image })
    }

    @Test
    fun optionalFieldsHaveDefaults() {
        val snapshot = parseSnapshot("""{"notifications":[{"id":"a","revision":1,"title":"T","body":null,"data":null}]}""")!!

        assertNull(snapshot.badge)
        assertEquals(SnapshotNotification("a", 1, "T", body = null, silent = false, data = null), snapshot.notifications.single())
    }

    @Test
    fun unknownFieldsAreIgnored() {
        val snapshot = parseSnapshot("""{"v":2,"notifications":[{"id":"a","revision":1,"title":"T","color":"red"}],"extra":{}}""")!!

        assertEquals("a", snapshot.notifications.single().id)
    }

    @Test
    fun nullMeansRejected() {
        assertNull(parseSnapshot("null"))
        assertNull(parseSnapshot("  null\n"))
    }

    @Test
    fun anythingElseThatIsNotASnapshotThrows() {
        assertFailsWith<JSONException> { parseSnapshot("") }
        assertFailsWith<JSONException> { parseSnapshot("<html>") }
        assertFailsWith<JSONException> { parseSnapshot("[]") }
    }

    @Test
    fun entriesMissingARequiredFieldAreSkipped() {
        val snapshot = parseSnapshot(
            """
            {"notifications": [
              {"revision": 1, "title": "no id"},
              {"id": "", "revision": 1, "title": "empty id"},
              {"id": "b", "title": "no revision"},
              {"id": "c", "revision": "3", "title": "revision as text"},
              {"id": "d", "revision": 4},
              {"id": 5, "revision": 5, "title": "numeric id"},
              "not an object",
              {"id": "ok", "revision": 6, "title": "kept"}
            ]}
            """,
        )!!

        assertEquals(listOf("ok"), snapshot.notifications.map { it.id })
    }

    @Test
    fun noNotificationsIsAnEmptyShade() {
        assertEquals(Snapshot(badge = 0, notifications = emptyList()), parseSnapshot("""{"badge":0}"""))
    }

    @Test
    fun aRepeatedIdKeepsTheFirstEntry() {
        val snapshot = parseSnapshot("""{"notifications":[{"id":"a","revision":2,"title":"first"},{"id":"a","revision":3,"title":"second"}]}""")!!

        assertEquals("first", snapshot.notifications.single().title)
    }

    @Test
    fun readsMoreOnlyFromANumberAndANegativeOneBecomesZero() {
        assertEquals(15, parseSnapshot("""{"more":15,"notifications":[]}""")!!.more)
        assertEquals(0, parseSnapshot("""{"notifications":[]}""")!!.more)
        assertEquals(0, parseSnapshot("""{"more":"15","notifications":[]}""")!!.more)
        assertEquals(0, parseSnapshot("""{"more":-2,"notifications":[]}""")!!.more)
    }

    @Test
    fun keepsAnInt64RevisionAndANegativeBadgeBecomesZero() {
        val snapshot = parseSnapshot("""{"badge":-3,"notifications":[{"id":"a","revision":9007199254740993,"title":"T"}]}""")!!

        assertEquals(9007199254740993L, snapshot.notifications.single().revision)
        assertEquals(0, snapshot.badge)
    }

    @Test
    fun keepsTheFirst50Entries() {
        val entries = (1..51).joinToString(",") { """{"id":"$it","revision":1,"title":"T"}""" }
        val snapshot = parseSnapshot("""{"notifications":[$entries]}""")!!

        assertEquals((1..50).map { "$it" }, snapshot.notifications.map { it.id })
    }

    @Test
    fun anEntryWithDataOver4KbIsDroppedAndTheOthersKept() {
        var dropped = 0
        val snapshot = parseSnapshot(
            """
            {"notifications": [
              {"id": "a", "revision": 1, "title": "T", "data": {"route": "/a"}},
              {"id": "big", "revision": 1, "title": "T", "data": {"blob": "${"x".repeat(10 * 1024)}"}},
              {"id": "b", "revision": 1, "title": "T"}
            ]}
            """,
            onDropped = { dropped++ },
        )!!

        assertEquals(listOf("a", "b"), snapshot.notifications.map { it.id })
        assertEquals(1, dropped)
    }

    /** Answers the snapshot call with [body] and [headers], without a network. */
    private fun fetch(body: String, headers: Headers = Headers.headersOf()) = fetchSnapshot(
        OkHttpClient.Builder().addInterceptor { chain ->
            Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1).code(200).message("").headers(headers)
                .body(body.toResponseBody()).build()
        }.build(),
        Config("https://x.supabase.co", "key", "snap", "Messages", "Connected", "Waiting", null),
        Credentials("topic", "secret"),
    )

    @Test
    fun aBodyOver1MbFailsTheRead() {
        val padding = "x".repeat(1 shl 20)

        assertEquals(SnapshotResult.Failed("snapshot too large"), fetch("""{"notifications":[],"padding":"$padding"}"""))
        assertEquals(SnapshotResult.Ok(Snapshot(1, emptyList())), fetch("""{"badge":1,"notifications":[]}"""))
    }

    @Test
    fun theClockOffsetIsTheServersDateHeaderMinusThePhonesClock() {
        // A phone an hour behind its server. The header has whole seconds, so up to 1 s is lost.
        val date = Headers.Builder().add("Date", Date(System.currentTimeMillis() + 3_600_000)).build()
        val offset = (fetch("""{"notifications":[]}""", date) as SnapshotResult.Ok).snapshot.clockOffset

        assertTrue(offset in 3_598_000L..3_600_000L, "$offset")
        assertEquals(0L, (fetch("""{"notifications":[]}""") as SnapshotResult.Ok).snapshot.clockOffset)
    }

    @Test
    fun readBytesCountsTheBodyStillGzippedAndTellsANewConnectionFromAReusedOne() {
        val json = """{"badge":0,"notifications":[]}""" + " ".repeat(2000)
        val gzipped = ByteArrayOutputStream().also { out -> GZIPOutputStream(out).use { it.write(json.toByteArray()) } }.toByteArray()
        ServerSocket(0).use { server ->
            // Two requests on one kept-alive connection, each answered with the gzipped body.
            thread(isDaemon = true) {
                server.accept().use { socket ->
                    val input = socket.getInputStream().bufferedReader()
                    repeat(2) {
                        var length = 0
                        while (true) {
                            val line = input.readLine()
                            if (line.isEmpty()) break
                            if (line.startsWith("Content-Length:", ignoreCase = true)) length = line.substringAfter(':').trim().toInt()
                        }
                        repeat(length) { input.read() }
                        socket.getOutputStream().apply {
                            write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Encoding: gzip\r\nContent-Length: ${gzipped.size}\r\n\r\n".toByteArray())
                            write(gzipped)
                            flush()
                        }
                    }
                }
            }
            val client = OkHttpClient()
            val config = Config("http://127.0.0.1:${server.localPort}", "key", "snap", "Messages", "Connected", "Waiting", null)
            val first = ReadBytes()
            val second = ReadBytes()

            assertEquals(SnapshotResult.Ok(Snapshot(0, emptyList())), fetchSnapshot(client, config, Credentials("topic", "secret"), first))
            assertEquals(SnapshotResult.Ok(Snapshot(0, emptyList())), fetchSnapshot(client, config, Credentials("topic", "secret"), second))
            assertTrue(first.newConnection)
            assertFalse(second.newConnection)
            assertEquals(gzipped.size.toLong(), first.responseBody)
            assertEquals("""{"p_topic":"topic","p_secret":"secret"}""".length.toLong(), first.requestBody)
            assertTrue(first.requestHeaders > 0 && first.responseHeaders > 0)
            assertTrue(second.toString().startsWith("connection=reused request="), second.toString())
        }
    }
}

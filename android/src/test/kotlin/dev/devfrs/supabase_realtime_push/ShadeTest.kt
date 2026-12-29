package dev.devfrs.supabase_realtime_push

import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.LocusId
import android.content.pm.ShortcutInfo
import android.content.pm.ShortcutManager
import android.graphics.Bitmap
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Looper
import android.provider.Settings
import androidx.core.app.NotificationCompat
import androidx.core.app.RemoteInput
import androidx.core.os.BundleCompat
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.GraphicsMode
import org.robolectric.shadows.ShadowLog
import org.robolectric.shadows.ShadowSystemClock
import org.robolectric.util.ReflectionHelpers
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.net.InetAddress
import java.net.ServerSocket
import java.time.Duration
import java.util.concurrent.CountDownLatch
import kotlin.concurrent.thread
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlin.test.fail

/** Real bitmaps: the large icon tests decode and scale PNGs. */
@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
internal class ShadeTest {
    private val context: Context = RuntimeEnvironment.getApplication()
    private val manager = context.getSystemService(NotificationManager::class.java)
    private val store = Store(context)
    private val config = Config(
        "https://x.supabase.co", "key", "snap", "Messages", "Connected", "Waiting", null,
        channels = mapOf("offers" to "Offers"),
    )

    @Before
    fun running() {
        store.credentialsOrCreate()
        store.config = config
        store.status = Store.RUNNING
    }

    private fun n(id: String, revision: Long = 1, channel: String? = null, largeIcon: String? = null) =
        SnapshotNotification(id, revision, "title $id", null, false, null, channel = channel, largeIcon = largeIcon)

    /** As read with the stored pair. */
    private fun Shade.apply(snapshot: Snapshot, config: Config) = apply(snapshot, config, store.credentials()!!)

    private fun Shade.apply(vararg notifications: SnapshotNotification) = apply(Snapshot(null, notifications.toList()), config)

    private fun shown(): Map<String, Notification> = manager.activeNotifications.associate { it.tag to it.notification }

    private fun Notification.template() = extras.getString(Notification.EXTRA_TEMPLATE)

    private fun Notification.picture() = BundleCompat.getParcelable(extras, Notification.EXTRA_PICTURE, Bitmap::class.java)

    private fun png(width: Int, height: Int): ByteArray = ByteArrayOutputStream().also {
        Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888).compress(Bitmap.CompressFormat.PNG, 100, it)
    }.toByteArray()

    /** As the reply receiver does: the entry, and the signature of what was posted, come back from [intent]. */
    private fun Shade.replyFailed(intent: Intent, text: CharSequence) =
        replyFailed(repliedTo(intent)!!, text, config, intent.getStringExtra(Shade.EXTRA_SIGNATURE), store.credentials()!!)

    /** Answers every request with [code] and [body], without a network, after [delay]. */
    private fun client(code: Int, body: ByteArray, delay: Duration = Duration.ZERO) = OkHttpClient.Builder().addInterceptor { chain ->
        ShadowSystemClock.advanceBy(delay)
        Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1).code(code).message("")
            .body(body.toResponseBody()).build()
    }.build()

    @Test
    fun postsEachUnderItsIdInItsDeclaredChannel() {
        Shade(context).apply(n("a"), n("b", channel = "offers"), n("c", channel = "undeclared"))

        val shown = shown()
        assertEquals(setOf("a", "b", "c"), shown.keys)
        assertEquals(Shade.MESSAGES_CHANNEL, shown.getValue("a").channelId)
        assertEquals(Shade.channelId("offers"), shown.getValue("b").channelId)
        assertEquals(Shade.MESSAGES_CHANNEL, shown.getValue("c").channelId)
        assertEquals("Offers", manager.getNotificationChannel(Shade.channelId("offers")).name)
    }

    @Test
    fun showsTheTimeOnlyWhenTheSnapshotHasOne() {
        Shade(context).apply(n("a").copy(time = 1796050800000), n("b"))

        val a = shown().getValue("a")
        assertEquals(1796050800000, a.`when`)
        assertTrue(a.extras.getBoolean(Notification.EXTRA_SHOW_WHEN))
        assertFalse(shown().getValue("b").extras.getBoolean(Notification.EXTRA_SHOW_WHEN))
    }

    @Test
    fun anExpiringEntryTimesOutOnTheServersClock() {
        // The server's clock is an hour ahead of the phone's; the entry expires a minute from the server's now.
        val hour = 3_600_000L
        val expiresAt = System.currentTimeMillis() + hour + 60_000
        Shade(context).apply(Snapshot(null, listOf(n("a").copy(expiresAt = expiresAt), n("b")), clockOffset = hour), config)

        val timeout = shown().getValue("a").timeoutAfter
        assertTrue(timeout in 50_000L..60_000L, "$timeout")
        assertEquals(0L, shown().getValue("b").timeoutAfter)
    }

    @Test
    fun offersMarkAsReadOnlyWhenTheSnapshotAsks() {
        Shade(context).apply(n("a").copy(markRead = true), n("b"))

        assertEquals(listOf("Mark as read"), shown().getValue("a").actions.map { it.title.toString() })
        assertTrue(shown().getValue("b").actions.isNullOrEmpty())
    }

    @Test
    fun showsAtMost3ActionsReplyThenTheButtonsThenMarkAsRead() {
        val approve = SnapshotAction("approve", "Approve")
        val decline = SnapshotAction("decline", "Decline")
        val ask = SnapshotAction("ask", "Ask")
        Shade(context).apply(
            n("all").copy(reply = true, markRead = true, actions = listOf(approve, decline, ask)),
            n("reply").copy(reply = true, markRead = true, actions = listOf(approve)),
            n("buttons").copy(markRead = true, actions = listOf(approve, decline, ask)),
            n("read").copy(markRead = true, actions = listOf(approve, decline)),
        )

        fun titles(id: String) = shown().getValue(id).actions.map { it.title.toString() }
        // Past 3, Mark as read is left out first, then the last buttons.
        assertEquals(listOf("Reply", "Approve", "Decline"), titles("all"))
        assertEquals(listOf("Reply", "Approve", "Mark as read"), titles("reply"))
        assertEquals(listOf("Approve", "Decline", "Ask"), titles("buttons"))
        assertEquals(listOf("Approve", "Decline", "Mark as read"), titles("read"))
    }

    @Test
    fun eachButtonHasItsOwnSealedImmutableIntentAndAsksToUnlock() {
        val buttons = listOf(SnapshotAction("approve", "Approve"), SnapshotAction("decline", "Decline"))
        Shade(context).apply(n("req:7").copy(actions = buttons), n("req:8").copy(actions = buttons))
        val actions = listOf("req:7", "req:8").flatMap { shown().getValue(it).actions.toList() }
        val key = store.tapKey()

        // One PendingIntent per (id, action): sharing one, the last button's extras would win.
        assertEquals(
            listOf("req:7" to "approve", "req:7" to "decline", "req:8" to "approve", "req:8" to "decline"),
            actions.map { shadowOf(it.actionIntent).savedIntent.run { getStringExtra(Shade.EXTRA_ID) to getStringExtra(Shade.EXTRA_ACTION) } },
        )
        for (a in actions) {
            assertTrue(a.isAuthenticationRequired)
            assertNull(a.remoteInputs)
            assertTrue((shadowOf(a.actionIntent).flags and PendingIntent.FLAG_IMMUTABLE) != 0)
        }
        val approve = shadowOf(actions.first().actionIntent).savedIntent
        assertTrue(Shade.isSealed(approve, key))
        // Another action, another request, other buttons for the repost, or a reply instead.
        assertFalse(Shade.isSealed(Intent(approve).putExtra(Shade.EXTRA_ACTION, "decline"), key))
        assertFalse(Shade.isSealed(Intent(approve).putExtra(Shade.EXTRA_ID, "req:9"), key))
        assertFalse(Shade.isSealed(Intent(approve).putExtra(Shade.EXTRA_ACTIONS, "[]"), key))
        assertFalse(Shade.isSealed(Intent(approve).apply { removeExtra(Shade.EXTRA_ACTION) }, key))
    }

    @Test
    fun aFailedActionRepostsTheNotificationWithNotSentAndItsActions() {
        val request = SnapshotNotification(
            "req:7", 1, "Leave request", "3 days", false, null, reply = true,
            actions = listOf(SnapshotAction("approve", "Approve"), SnapshotAction("decline", "Decline")),
        )
        val shade = Shade(context)
        shade.apply(Snapshot(null, listOf(request)), config)
        val approve = shadowOf(shown().getValue("req:7").actions.single { it.title.toString() == "Approve" }.actionIntent).savedIntent

        // As the reply receiver does for a button: the entry from the intent, and no text.
        shade.replyFailed(approve, "")

        val repost = shown().getValue("req:7")
        assertEquals("Not sent", repost.extras.getCharSequence(Notification.EXTRA_SUB_TEXT).toString())
        assertNull(repost.extras.getCharSequenceArray(Notification.EXTRA_REMOTE_INPUT_HISTORY))
        assertEquals(listOf("Reply", "Approve", "Decline"), repost.actions.map { it.title.toString() })
    }

    @Test
    fun postsAProgressBarAndOngoingAndUpdatesThemQuietlyButNeverOnTheLockScreenVersion() {
        val order = n("order").copy(progress = Progress(3, 5), ongoing = true, lockScreen = "redacted", publicTitle = "Order update")
        val shade = Shade(context)
        shade.apply(order, n("upload").copy(progress = Progress(0, 0, indeterminate = true)), n("plain"))

        fun Notification.progress() = extras.run {
            Triple(getInt(Notification.EXTRA_PROGRESS), getInt(Notification.EXTRA_PROGRESS_MAX), getBoolean(Notification.EXTRA_PROGRESS_INDETERMINATE))
        }
        fun Notification.ongoing() = (flags and Notification.FLAG_ONGOING_EVENT) != 0
        val shown = shown()
        assertEquals(Triple(3, 5, false), shown.getValue("order").progress())
        assertTrue(shown.getValue("order").ongoing())
        assertEquals(Triple(0, 0, false), shown.getValue("order").publicVersion.progress())
        assertEquals(Triple(0, 0, true), shown.getValue("upload").progress())
        assertEquals(Triple(0, 0, false), shown.getValue("plain").progress())
        assertFalse(shown.getValue("plain").ongoing())

        // Same revision: the bar moves without ringing.
        shade.apply(order.copy(progress = Progress(4, 5)), n("upload").copy(progress = Progress(0, 0, indeterminate = true)), n("plain"))
        val moved = shown().getValue("order")
        assertEquals(Triple(4, 5, false), moved.progress())
        assertTrue((moved.flags and Notification.FLAG_ONLY_ALERT_ONCE) != 0)
    }

    /** A shade whose user lets the app post Live Updates, or not. */
    private fun promoting(allowed: Boolean) = object : Shade(context) {
        override fun canPromote() = allowed
    }

    private val live = n("order").copy(progress = Progress(3, 5), ongoing = true)

    private fun declarePromotion() = shadowOf(RuntimeEnvironment.getApplication()).grantPermissions("android.permission.POST_PROMOTED_NOTIFICATIONS")

    private fun Notification.requestsPromotion() = extras.getBoolean(Shade.EXTRA_REQUEST_PROMOTED_ONGOING)

    @Test
    @org.robolectric.annotation.Config(sdk = [36])
    fun onAndroid16ALiveStatusTheAppMayPromoteAsksToBeALiveUpdate() {
        declarePromotion()
        promoting(true).apply(
            live,
            n("upload").copy(progress = Progress(0, 0, indeterminate = true), ongoing = true),
            // Not ongoing, without a bar, or a conversation: no request.
            n("done").copy(progress = Progress(5, 5)),
            n("waiting").copy(ongoing = true),
            n("chat").copy(progress = Progress(3, 5), ongoing = true, sender = "Ana"),
        )

        val shown = shown()
        assertEquals(listOf("order", "upload"), shown.filterValues { it.requestsPromotion() }.keys.sorted())
        // The bar stays the classic one.
        val order = shown.getValue("order")
        assertEquals(3, order.extras.getInt(Notification.EXTRA_PROGRESS))
        assertEquals(5, order.extras.getInt(Notification.EXTRA_PROGRESS_MAX))
    }

    @Test
    @org.robolectric.annotation.Config(sdk = [36])
    fun onAndroid16NoRequestWithoutThePermissionOrWhenTheUserTurnedItOff() {
        // This test app does not declare POST_PROMOTED_NOTIFICATIONS.
        promoting(true).apply(live)
        assertFalse(shown().getValue("order").requestsPromotion())

        declarePromotion()
        val off = promoting(false)
        off.clear()
        store.clearMemory()
        off.apply(live)
        assertFalse(shown().getValue("order").requestsPromotion())
    }

    @Test
    fun belowAndroid16ALiveStatusNeverAsks() {
        declarePromotion()
        promoting(true).apply(live)

        assertFalse(shown().getValue("order").requestsPromotion())
    }

    @Test
    fun aHiddenOrRedactedNotificationKeepsItsContentOffTheLockScreen() {
        Shade(context).apply(
            n("hidden").copy(body = "Exam result: positive", lockScreen = "hidden"),
            n("redacted").copy(body = "Invoice overdue", reply = true, lockScreen = "redacted", publicTitle = "New message"),
            n("untitled").copy(lockScreen = "redacted"),
            n("plain"),
        )

        val shown = shown()
        assertEquals(Notification.VISIBILITY_SECRET, shown.getValue("hidden").visibility)
        assertNull(shown.getValue("hidden").publicVersion)
        val redacted = shown.getValue("redacted")
        assertEquals(Notification.VISIBILITY_PRIVATE, redacted.visibility)
        // The lock screen gets the public title alone: no body, picture or action.
        assertEquals("New message", redacted.publicVersion.extras.getCharSequence(Notification.EXTRA_TITLE).toString())
        assertNull(redacted.publicVersion.extras.getCharSequence(Notification.EXTRA_TEXT))
        assertNull(redacted.publicVersion.getLargeIcon())
        assertTrue(redacted.publicVersion.actions.isNullOrEmpty())
        // Without a public title, still a public version: none of the notification's text.
        assertNull(shown.getValue("untitled").publicVersion.extras.getCharSequence(Notification.EXTRA_TITLE))
        // Untouched: Android's default, which follows the user's lock screen setting.
        assertEquals(Notification.VISIBILITY_PRIVATE, shown.getValue("plain").visibility)
        assertNull(shown.getValue("plain").publicVersion)
    }

    @Test
    fun aFailedReplyRepostsARedactedNotificationStillRedacted() {
        val chat = SnapshotNotification("chat", 1, "Ana", "Hi", false, null, reply = true, lockScreen = "redacted", publicTitle = "New message")
        val shade = Shade(context)
        shade.apply(Snapshot(null, listOf(chat)), config)
        // The reply receiver rebuilds the entry from these extras, sealed with the rest.
        val intent = shadowOf(shown().getValue("chat").actions.single { it.remoteInputs != null }.actionIntent).savedIntent
        assertEquals("redacted", intent.getStringExtra(Shade.EXTRA_LOCK_SCREEN))
        assertEquals("New message", intent.getStringExtra(Shade.EXTRA_PUBLIC_TITLE))
        assertFalse(Shade.isSealed(Intent(intent).apply { removeExtra(Shade.EXTRA_LOCK_SCREEN) }, store.tapKey()))

        shade.replyFailed(intent, "on my way")

        val repost = shown().getValue("chat")
        assertEquals("Not sent", repost.extras.getCharSequence(Notification.EXTRA_SUB_TEXT).toString())
        assertEquals(Notification.VISIBILITY_PRIVATE, repost.visibility)
        assertEquals("New message", repost.publicVersion.extras.getCharSequence(Notification.EXTRA_TITLE).toString())
        assertNull(repost.publicVersion.extras.getCharSequence(Notification.EXTRA_SUB_TEXT))
    }

    @Test
    fun aFailedReplyRepostKeepsMarkAsRead() {
        val chat = SnapshotNotification("chat", 1, "Ana", "Hi", false, null, reply = true, markRead = true)
        val shade = Shade(context)
        shade.apply(Snapshot(null, listOf(chat)), config)
        val intent = shadowOf(shown().getValue("chat").actions.single { it.remoteInputs != null }.actionIntent).savedIntent
        assertFalse(Shade.isSealed(Intent(intent).putExtra(Shade.EXTRA_MARK_READ, false), store.tapKey()))

        // As the reply receiver does: the entry comes back from the intent.
        shade.replyFailed(intent, "on my way")

        val repost = shown().getValue("chat")
        assertEquals("Not sent", repost.extras.getCharSequence(Notification.EXTRA_SUB_TEXT).toString())
        assertEquals(listOf("Reply", "Mark as read"), repost.actions.map { it.title.toString() })
    }

    @Test
    fun aRefusalShowsItsReasonAfterNotSent() {
        val chat = SnapshotNotification("chat", 1, "Ana", "Hi", false, null, reply = true)
        val shade = Shade(context)
        shade.apply(Snapshot(null, listOf(chat)), config)

        shade.replyFailed(chat, "on my way", config, null, store.credentials()!!, reason = "Wait a minute")

        assertEquals("Not sent: Wait a minute", shown().getValue("chat").extras.getCharSequence(Notification.EXTRA_SUB_TEXT).toString())
    }

    @Test
    fun theReplyAndButtonIntentsCarryEveryFieldOfTheEntry() {
        // Every field set, so a field the intent forgets fails here instead of vanishing from "Not sent".
        val offset = 5_000L
        val chat = SnapshotNotification(
            "chat", 7, "Ana", "Hi", false, """{"room":1}""", reply = true, channel = "chats",
            largeIcon = "https://example.com/ana.png", time = 1_700_000_000_000, markRead = true,
            lockScreen = "redacted", publicTitle = "New message", expiresAt = System.currentTimeMillis() + 3_600_000,
            image = "https://example.com/map.png", group = "chats", progress = Progress(3, 5), ongoing = true,
            actions = listOf(SnapshotAction("approve", "Approve")), sender = "Ana", conversationTitle = "Team",
        )
        // apply leaves out an icon or an image that is not downloaded yet.
        LargeIcons.prefetch(client(200, png(64, 64)), listOf(chat), 256)
        val shade = Shade(context)
        shade.apply(Snapshot(null, listOf(chat), clockOffset = offset), config)
        val actions = shown().getValue("chat").actions
        val intent = shadowOf(actions.single { it.remoteInputs != null }.actionIntent).savedIntent

        // The expiry comes back on the phone's clock, since replyFailed posts without the offset.
        val replied = repliedTo(intent)!!
        assertEquals(chat.copy(expiresAt = chat.expiresAt!! - offset), replied)
        // A failed action reposts from its own intent: the same entry.
        assertEquals(replied, repliedTo(shadowOf(actions.single { it.title.toString() == "Approve" }.actionIntent).savedIntent))

        shade.replyFailed(intent, "on my way")
        assertTrue(shown().getValue("chat").timeoutAfter > 0)
        assertEquals("Team", shown().getValue("chat").conversation()?.conversationTitle.toString())
    }

    @Test
    fun aReplyThatFailsAfterTheExpiryRemovesTheNotification() {
        // The server's clock is an hour ahead; the entry expires a minute from now.
        val hour = 3_600_000L
        val chat = SnapshotNotification("chat", 1, "Ana", "Code 4821", false, null, reply = true, expiresAt = System.currentTimeMillis() + hour + 60_000)
        val shade = Shade(context)
        shade.apply(Snapshot(null, listOf(chat), clockOffset = hour), config)
        val replied = repliedTo(shadowOf(shown().getValue("chat").actions.single { it.remoteInputs != null }.actionIntent).savedIntent)!!

        // Shade reads the real clock (ShadowSystemClock does not reach it), so the expiry moves back instead.
        // 30 s on: 30 s left on the phone's clock, the intent's. Against the server's, an hour ahead, it would look expired.
        shade.replyFailed(replied.copy(expiresAt = replied.expiresAt!! - 30_000), "on my way", config, null, store.credentials()!!)
        assertEquals("Not sent", shown().getValue("chat").extras.getCharSequence(Notification.EXTRA_SUB_TEXT).toString())

        // 61 s on: expired, so it goes instead of alerting again.
        shade.replyFailed(replied.copy(expiresAt = replied.expiresAt!! - 61_000), "on my way", config, null, store.credentials()!!)
        assertNull(shown()["chat"])
    }

    @Test
    fun postsNothingOnceStopped() {
        store.status = Store.STOPPED
        Shade(context).apply(n("a"))

        assertTrue(shown().isEmpty())
    }

    @Test
    fun nothingANotificationSaysIsSavedOnDisk() {
        // SharedPreferences, which Auto Backup copies.
        Shade(context).apply(n("a").copy(body = "a private message", data = """{"k":"private value"}""", reply = true))

        val saved = context.getSharedPreferences("dev.devfrs.supabase_realtime_push", Context.MODE_PRIVATE).all.values.joinToString()
        assertFalse("private" in saved, saved)
        assertFalse("title a" in saved, saved)
    }

    @Test
    fun theFirstSnapshotAfterTheUpgradeRepostsQuietlyAndKeepsWhatWasSwiped() {
        val shade = Shade(context)
        shade.apply(n("a"), n("b"))
        shade.dismissed("b", 1)
        // As 0.2.0 saved it: the entry's JSON text, which no hash matches.
        store.saveMemory(store.memory().copy(posted = mapOf("a" to """[1,"title a",null,false]""")))

        shade.apply(n("a"), n("b"))

        assertEquals(setOf("a"), shown().keys)
        assertTrue((shown().getValue("a").flags and Notification.FLAG_ONLY_ALERT_ONCE) != 0)
        assertEquals(64, store.memory().posted.getValue("a").length)
    }

    @Test
    fun aSwipedNotificationStaysAwayUntilItsRevisionGrows() {
        val shade = Shade(context)
        shade.apply(n("a"))
        shade.dismissed("a", 1)
        shade.apply(n("a"))
        assertTrue(shown().isEmpty())

        shade.apply(n("a", revision = 2))
        assertEquals(setOf("a"), shown().keys)
    }

    @Test
    fun aLateDismissalOfAnOlderRevisionLeavesTheNewerOneShown() {
        val shade = Shade(context)
        shade.apply(n("a", revision = 2))

        shade.dismissed("a", 1)
        assertEquals(setOf("a"), shown().keys)

        shade.dismissed("a", 2)
        assertTrue(shown().isEmpty())
    }

    @Test
    fun anEntryThatFailsIsSkippedAndTheOthersAreRemembered() {
        val shade = object : Shade(context) {
            // As PendingIntent.getActivity does on a device for extras past the binder's limit.
            override fun openApp(n: SnapshotNotification?): PendingIntent? =
                if (n?.id == "bad") throw RuntimeException("TransactionTooLargeException") else super.openApp(n)
        }
        shade.apply(n("a"), n("bad"), n("b"))

        assertEquals(setOf("a", "b"), shown().keys)
        // Saved despite the failure, so the next snapshot does not ring again for them.
        assertTrue(store.memory().alerted.keys.containsAll(setOf("a", "b")))
    }

    @Test
    fun clearRemovesWhatItPosted() {
        val shade = Shade(context)
        shade.apply(Snapshot(null, listOf(n("a").copy(group = "g"), n("b").copy(group = "g")), more = 3), config)
        shade.clear()

        assertTrue(manager.activeNotifications.isEmpty())
    }

    @Test
    fun silentOnScreenPostsNothingNewWhileAnActivityIsStarted() {
        Focus.follow(RuntimeEnvironment.getApplication())
        val silent = config.copy(silentOnScreen = true)
        val shade = Shade(context)
        shade.apply(Snapshot(null, listOf(n("a"))), silent)
        val listed = Snapshot(null, listOf(n("a", revision = 2), n("b")), more = 3)

        val activity = Robolectric.buildActivity(Activity::class.java).create().start()
        shade.apply(listed, silent)
        // Neither "b" nor "+3 more": only "a", updated quietly.
        assertEquals(setOf("a"), shown().keys)
        val a = shown().getValue("a")
        assertEquals(2L, a.extras.getLong(Shade.EXTRA_REVISION))
        assertTrue((a.flags and Notification.FLAG_ONLY_ALERT_ONCE) != 0)

        activity.stop()
        shade.apply(listed, silent)
        assertEquals(setOf("a", "b", null), shown().keys)
        assertTrue((shown().getValue("b").flags and Notification.FLAG_ONLY_ALERT_ONCE) != 0)
    }

    @Test
    fun silentOnScreenTellsDartWhatWouldHaveRungOnce() {
        Focus.follow(RuntimeEnvironment.getApplication())
        val silent = config.copy(silentOnScreen = true)
        val shade = Shade(context)
        shade.apply(Snapshot(null, listOf(n("a"), n("b"))), silent)
        // A newer revision, one already alerted, a new one, the one on screen and a quiet one.
        val listed = Snapshot(null, listOf(n("a", revision = 2), n("b"), n("c"), n("open"), n("quiet").copy(silent = true)))

        val activity = Robolectric.buildActivity(Activity::class.java).create().start()
        Focus.id = "open"
        try {
            assertEquals(setOf("a", "c"), shade.apply(listed, silent).silenced)
            // Remembered as alerted: the next snapshot does not tell them again.
            assertEquals(emptySet(), shade.apply(listed, silent).silenced)
            assertEquals(setOf("a"), shade.apply(Snapshot(null, listOf(n("a", revision = 3))), silent).silenced)
        } finally {
            Focus.id = null
        }

        // Off screen the shade rings itself.
        activity.stop()
        assertEquals(emptySet(), shade.apply(Snapshot(null, listOf(n("d"))), silent).silenced)
    }

    @Test
    fun byDefaultTheAppOnScreenStillGetsNewEntriesThatRing() {
        Focus.follow(RuntimeEnvironment.getApplication())
        Robolectric.buildActivity(Activity::class.java).create().start()

        val applied = Shade(context).apply(n("b"))

        assertEquals(0, shown().getValue("b").flags and Notification.FLAG_ONLY_ALERT_ONCE)
        assertEquals(Shade.Applied(listOf(n("b")), emptySet()), applied)
    }

    @Test
    fun oneQuietSummaryTellsWhatTheSnapshotLeftOutAndStaysOutOfReconciling() {
        val opened = mutableListOf<String?>()
        val shade = object : Shade(context) {
            override fun openApp(n: SnapshotNotification?): PendingIntent? = super.openApp(n).also { opened += n?.id }
        }
        fun summary() = manager.activeNotifications.filter { it.id == Shade.MORE_ID }.map { it.notification }
        fun title() = summary().single().extras.getCharSequence(Notification.EXTRA_TITLE).toString()

        shade.apply(Snapshot(25, listOf(n("a"), n("b")), more = 15), config)
        assertEquals("+15 more", title())
        val more = summary().single()
        assertEquals(Shade.MORE_CHANNEL, more.channelId)
        assertFalse(manager.getNotificationChannel(Shade.MORE_CHANNEL).canShowBadge())
        // The badge stays on the first entry; the summary is no entry of the memory.
        assertEquals(0, more.number)
        assertEquals(25, manager.activeNotifications.single { it.tag == "a" }.notification.number)
        assertEquals(setOf("a", "b"), store.memory().posted.keys)
        // Its tap opens the app with nothing for Dart.
        assertEquals(listOf("a", "b", null), opened)

        shade.apply(Snapshot(26, listOf(n("a"), n("b")), more = 16), config)
        assertEquals("+16 more", title())

        // An entry leaving the shade leaves the summary alone.
        shade.apply(Snapshot(25, listOf(n("a")), more = 16), config)
        assertEquals("+16 more", title())
        assertEquals(listOf("a"), manager.activeNotifications.filter { it.id == Shade.NOTIFICATION_ID }.map { it.tag })

        shade.apply(Snapshot(1, listOf(n("a"))), config)
        assertTrue(summary().isEmpty())
        assertEquals(setOf("a"), shown().keys)
    }

    private fun summaries(): Map<String, Notification> =
        manager.activeNotifications.filter { it.id == Shade.GROUP_ID }.associate { it.tag to it.notification }

    @Test
    fun twoOrMoreOfAGroupShareOneQuietSummaryThatStaysOutOfReconciling() {
        val opened = mutableListOf<String?>()
        val shade = object : Shade(context) {
            override fun openApp(n: SnapshotNotification?): PendingIntent? = super.openApp(n).also { opened += n?.id }
        }
        val chats = listOf(n("a").copy(group = "chats"), n("b").copy(group = "chats"))

        shade.apply(Snapshot(3, chats + n("c").copy(group = "orders") + n("d")), config)
        // One of "orders" is no bundle.
        val summary = summaries().getValue("chats")
        assertEquals(setOf("chats"), summaries().keys)
        assertTrue(NotificationCompat.isGroupSummary(summary))
        assertEquals(listOf("chats", "chats", "orders").map { Shade.groupKey(it) }, listOf("a", "b", "c").map { shown().getValue(it).group })
        assertEquals(Shade.groupKey("chats"), summary.group)
        // Silent, out of the launcher badge, which stays on the first entry, and no entry of the memory.
        assertEquals(Notification.GROUP_ALERT_CHILDREN, summary.groupAlertBehavior)
        assertEquals(Shade.MORE_CHANNEL, summary.channelId)
        assertEquals(0, summary.number)
        assertEquals(3, shown().getValue("a").number)
        assertEquals(setOf("a", "b", "c", "d"), store.memory().posted.keys)
        // Its tap opens the app with nothing for Dart.
        assertEquals(listOf("a", "b", "c", "d", null), opened)

        // Unchanged, so not posted again.
        shade.apply(Snapshot(3, chats + n("c").copy(group = "orders") + n("d")), config)
        assertEquals(5, opened.size)

        // Cancelling it would take "a" with it: it stays while "a" is shown, and goes with it.
        shade.apply(Snapshot(3, chats.take(1)), config)
        assertEquals(setOf("chats"), summaries().keys)
        shade.apply(Snapshot(3, listOf(n("d"))), config)
        assertTrue(summaries().isEmpty())
    }

    @Test
    fun aTimeoutIsNoDismissalSoALaterExpiryBringsItBack() {
        fun swipedOrTimedOut(expiresIn: Long): Boolean {
            val entry = n("a").copy(expiresAt = System.currentTimeMillis() + expiresIn)
            Shade(context).apply(entry)
            val swipe = shown().getValue("a").deleteIntent
            if (expiresIn < 60_000) Thread.sleep(expiresIn + 10)
            manager.cancelAll()
            swipe.send()
            shadowOf(Looper.getMainLooper()).idle()
            // The receiver works on a thread of its own.
            val until = System.nanoTime() + 2_000_000_000
            while (store.memory().dismissed.isEmpty() && System.nanoTime() < until) Thread.sleep(20)
            // The same revision, with more time.
            Shade(context).apply(n("a").copy(expiresAt = System.currentTimeMillis() + 3_600_000))
            return "a" in shown()
        }
        assertTrue(swipedOrTimedOut(expiresIn = 200))
        manager.cancelAll()
        assertFalse(swipedOrTimedOut(expiresIn = 600_000))
    }

    @Test
    fun aReplySentBeforeASignOutDismissesNothingOfTheNextUser() {
        val previous = store.credentials()!!
        store.forgetDevice()
        store.credentialsOrCreate()
        store.status = Store.RUNNING
        Shade(context).apply(n("a"))

        Shade(context).dismissed("a", 1, previous)
        assertEquals(setOf("a"), shown().keys)
        assertTrue(store.memory().dismissed.isEmpty())
    }

    @Test
    fun aSummaryGoesWhenTheLastEntryOfItsGroupLeavesBetweenSnapshots() {
        val shade = Shade(context)
        shade.apply(Snapshot(null, listOf(n("a").copy(group = "chats"), n("b").copy(group = "chats"))), config)

        // A swipe, a tap or a timeout of one: the other is left.
        shade.dismissed("a", 1)
        assertEquals(setOf("chats"), summaries().keys)
        // Opened in the app: nothing left, so it would show alone, empty.
        shade.focused("b")
        assertTrue(summaries().isEmpty())
    }

    /** A launch activity, which a conversation's shortcut opens: the test app has none. */
    private fun launcher() {
        val activity = ComponentName(context, "dev.devfrs.Launcher")
        shadowOf(context.packageManager).addActivityIfNotPresent(activity)
        shadowOf(context.packageManager).addIntentFilterForActivity(activity, IntentFilter(Intent.ACTION_MAIN).apply { addCategory(Intent.CATEGORY_LAUNCHER) })
    }

    private fun Notification.conversation() = NotificationCompat.MessagingStyle.extractMessagingStyleFromNotification(this)

    private fun shortcuts(): List<ShortcutInfo> = context.getSystemService(ShortcutManager::class.java).dynamicShortcuts

    @Test
    fun aSenderPostsAConversationWithItsPictureAndALongLivedShortcut() {
        launcher()
        val url = "https://x/ana.png"
        val chat = n("chat:42", largeIcon = url).copy(body = "See you at 3", sender = "Ana", reply = true, markRead = true, group = "chats")
        LargeIcons.prefetch(client(200, png(64, 64)), listOf(chat), 256)
        Shade(context).apply(chat)

        val posted = shown().getValue("chat:42")
        val message = posted.conversation()!!.messages.single()
        assertEquals("See you at 3", message.text.toString())
        assertEquals("Ana", message.person?.name.toString())
        assertNotNull(message.person?.icon)
        assertFalse(posted.conversation()!!.isGroupConversation)
        // What Android 11+ needs for its Conversations section: a long-lived shortcut with the person, named by the notification.
        val shortcut = shortcuts().single()
        assertEquals(Shade.shortcutId("chat:42"), shortcut.id)
        assertEquals(shortcut.id, posted.shortcutId)
        assertEquals(LocusId(shortcut.id), shortcut.locusId)
        assertEquals(shortcut.locusId, posted.locusId)
        assertTrue(ReflectionHelpers.callInstanceMethod<Boolean>(shortcut, "isLongLived"))
        assertEquals(listOf("Ana"), ReflectionHelpers.callInstanceMethod<Array<android.app.Person>>(shortcut, "getPersons").map { it.name.toString() })
        assertEquals("Ana", shortcut.shortLabel.toString())
        assertEquals(context.packageManager.getLaunchIntentForPackage(context.packageName)!!.component, shortcut.intent?.component)
        // The rest as on any entry.
        assertEquals(listOf("Reply", "Mark as read"), posted.actions.map { it.title.toString() })
        assertEquals(Shade.groupKey("chats"), posted.group)
    }

    @Test
    fun beforeAndroid11AConversationPushesNoShortcut() {
        launcher()
        val sdk = Build.VERSION.SDK_INT
        ReflectionHelpers.setStaticField(Build.VERSION::class.java, "SDK_INT", Build.VERSION_CODES.Q)
        try {
            Shade(context).apply(n("chat").copy(body = "Hi", sender = "Ana"))
        } finally {
            ReflectionHelpers.setStaticField(Build.VERSION::class.java, "SDK_INT", sdk)
        }

        val chat = shown().getValue("chat")
        assertEquals("Ana", chat.conversation()!!.messages.single().person?.name.toString())
        assertNull(chat.shortcutId)
        assertTrue(shortcuts().isEmpty())
    }

    @Test
    fun aConversationTitleMakesAGroupConversation() {
        launcher()
        Shade(context).apply(n("team").copy(body = "Standup at 10", sender = "Ana", conversationTitle = "Team"))

        val style = shown().getValue("team").conversation()!!
        assertTrue(style.isGroupConversation)
        assertEquals("Team", style.conversationTitle.toString())
        assertEquals("Ana", style.messages.single().person?.name.toString())
        assertEquals("Team", shortcuts().single().shortLabel.toString())
    }

    @Test
    fun withoutASenderAnEntryKeepsItsStyleAndPushesNoShortcut() {
        launcher()
        Shade(context).apply(n("a").copy(body = "Your order shipped"))

        val a = shown().getValue("a")
        assertEquals(Notification.BigTextStyle::class.java.name, a.template())
        assertNull(a.shortcutId)
        assertTrue(shortcuts().isEmpty())
    }

    @Test
    fun aNewMessageAtTheSameRevisionIsAQuietUpdate() {
        val chat = n("chat").copy(body = "Hi", sender = "Ana")
        val shade = Shade(context)
        shade.apply(chat)
        shade.apply(chat.copy(body = "Are you there?"))

        val updated = shown().getValue("chat")
        assertEquals("Are you there?", updated.conversation()!!.messages.single().text.toString())
        assertTrue((updated.flags and Notification.FLAG_ONLY_ALERT_ONCE) != 0)
    }

    @Test
    fun anIdPastAndroidsShortcutIdLimitStillMatchesItsShortcut() {
        launcher()
        // Android cuts a shortcut id past 1000 characters: the notification would then name none.
        val id = "chat:" + "x".repeat(2000)
        Shade(context).apply(n(id).copy(sender = "Ana"))

        assertEquals(shortcuts().single().id, shown().getValue(id).shortcutId)
    }

    @Test
    fun showsALargeIconOnceItIsDownloaded() {
        val url = "https://x/shade.png"
        LargeIcons.prefetch(client(200, png(64, 64)), listOf(n("a", largeIcon = url)), 256)
        Shade(context).apply(n("a", largeIcon = url), n("b", largeIcon = "https://x/never-fetched.png"))

        assertNotNull(shown().getValue("a").getLargeIcon())
        assertNull(shown().getValue("b").getLargeIcon())
    }

    @Test
    fun skipsAFailedOrOversizedIcon() {
        LargeIcons.prefetch(client(404, png(64, 64)), listOf(n("a", largeIcon = "https://x/404.png")), 256)
        LargeIcons.prefetch(client(200, ByteArray((1 shl 20) + 1)), listOf(n("a", largeIcon = "https://x/huge.png")), 256)
        LargeIcons.prefetch(client(200, "not a picture".toByteArray()), listOf(n("a", largeIcon = "https://x/text.png")), 256)

        assertNull(LargeIcons.get("https://x/404.png"))
        assertNull(LargeIcons.get("https://x/huge.png"))
        assertNull(LargeIcons.get("https://x/text.png"))
    }

    @Test
    fun aSlowImageHostUsesUpTheSnapshotsBudget() {
        val slow = client(200, png(64, 64), delay = Duration.ofSeconds(6))
        LargeIcons.prefetch(slow, listOf(n("a", largeIcon = "https://x/first.png"), n("b", largeIcon = "https://x/second.png")), 256)

        assertNotNull(LargeIcons.get("https://x/first.png"))
        assertNull(LargeIcons.get("https://x/second.png"))
    }

    @Test
    fun aFullSnapshotOfIconsStaysCachedForTheNextOne() {
        var requests = 0
        val counting = OkHttpClient.Builder().addInterceptor { chain ->
            requests++
            Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1).code(200).message("")
                .body(png(256, 256).toResponseBody()).build()
        }.build()
        // The default snapshot's 20, each at the xxxhdpi size: 256 px, 256 KB decoded.
        val twenty = (1..20).map { n("$it", largeIcon = "https://x/full-$it.png") }

        LargeIcons.prefetch(counting, twenty, 256)
        LargeIcons.prefetch(counting, twenty, 256)

        assertEquals(20, requests)
        twenty.forEach { assertNotNull(LargeIcons.get(it.largeIcon)) }
    }

    @Test
    fun aChannelDroppedFromStartIsDeletedAndAConversationsChannelWithIt() {
        val shade = Shade(context)
        shade.createChannels(config)
        assertNotNull(manager.getNotificationChannel(Shade.channelId("offers")))
        // What Android 11+ makes once the user changes one conversation's settings.
        val conversation = "${Shade.channelId("offers")} : ${Shade.shortcutId("chat:42")}"
        manager.createNotificationChannel(
            NotificationChannel(conversation, "Ana", NotificationManager.IMPORTANCE_HIGH).apply { setConversationId(Shade.channelId("offers"), Shade.shortcutId("chat:42")) },
        )

        // Still listed: the user's settings for that conversation stay.
        shade.createChannels(config)
        assertNotNull(manager.getNotificationChannel(conversation))

        shade.createChannels(config.copy(channels = emptyMap()))

        assertNull(manager.getNotificationChannel(Shade.channelId("offers")))
        assertNull(manager.getNotificationChannel(conversation))
        assertNotNull(manager.getNotificationChannel(Shade.MESSAGES_CHANNEL))
    }

    @Test
    @Suppress("DEPRECATION") // Notification.priority: what Android 7, which has no channels, goes by.
    fun eachChannelGetsItsImportance() {
        val quiet = config.copy(
            channels = mapOf("chat" to "Chat", "news" to "News", "offers" to "Offers"),
            channelImportance = mapOf("news" to NotificationManager.IMPORTANCE_DEFAULT, "offers" to NotificationManager.IMPORTANCE_LOW),
        )
        Shade(context).apply(Snapshot(null, listOf(n("a", channel = "chat"), n("b", channel = "news"), n("c", channel = "offers"))), quiet)

        fun importance(id: String) = manager.getNotificationChannel(id).importance
        assertEquals(NotificationManager.IMPORTANCE_HIGH, importance(Shade.MESSAGES_CHANNEL))
        assertEquals(NotificationManager.IMPORTANCE_HIGH, importance(Shade.channelId("chat")))
        assertEquals(NotificationManager.IMPORTANCE_DEFAULT, importance(Shade.channelId("news")))
        assertEquals(NotificationManager.IMPORTANCE_LOW, importance(Shade.channelId("offers")))
        assertEquals(
            listOf(Notification.PRIORITY_HIGH, Notification.PRIORITY_DEFAULT, Notification.PRIORITY_LOW),
            listOf("a", "b", "c").map { shown().getValue(it).priority },
        )
    }

    private val urgent = config.copy(
        channels = mapOf("alarms" to "Alarms", "chat" to "Chat"),
        channelImportance = mapOf("alarms" to NotificationManager.IMPORTANCE_MAX),
    )

    /** As an app's manifest that asks for USE_FULL_SCREEN_INTENT: this test app's does not. */
    private fun declareFullScreen() {
        val info = shadowOf(context.packageManager).getInternalMutablePackageInfo(context.packageName)
        info.requestedPermissions = arrayOf(*info.requestedPermissions.orEmpty(), android.Manifest.permission.USE_FULL_SCREEN_INTENT)
    }

    @Test
    @Suppress("DEPRECATION") // Notification.priority: what Android 7, which has no channels, goes by.
    fun anUrgentChannelPostsAlarmsAndAsksToBypassDoNotDisturb() {
        launcher()
        Shade(context).apply(Snapshot(null, listOf(n("a", channel = "alarms"), n("b", channel = "chat"))), urgent)

        val alarms = manager.getNotificationChannel(Shade.channelId("alarms"))
        assertEquals(NotificationManager.IMPORTANCE_HIGH, alarms.importance)
        assertTrue(alarms.canBypassDnd())
        assertFalse(manager.getNotificationChannel(Shade.channelId("chat")).canBypassDnd())
        val a = shown().getValue("a")
        assertEquals(Notification.CATEGORY_ALARM, a.category)
        assertEquals(Notification.PRIORITY_MAX, a.priority)
        assertNull(shown().getValue("b").category)
        // Without USE_FULL_SCREEN_INTENT in the app's manifest.
        assertNull(a.fullScreenIntent)
    }

    @Test
    fun anUrgentNotificationThatAlertsOpensTheAppFullScreenWhenTheAppDeclaresIt() {
        launcher()
        declareFullScreen()
        val shade = Shade(context)
        shade.apply(Snapshot(null, listOf(n("a", channel = "alarms"), n("b", channel = "chat"))), urgent)

        // The app as a plain open, not a tap: that would dismiss the notification and stop its sound.
        val full = shadowOf(shown().getValue("a").fullScreenIntent).savedIntent
        assertEquals(context.packageManager.getLaunchIntentForPackage(context.packageName)!!.component, full.component)
        assertNull(full.action)
        assertNull(shown().getValue("b").fullScreenIntent)

        // A quiet update, same revision, does not take over the screen again.
        shade.apply(Snapshot(null, listOf(n("a", channel = "alarms").copy(body = "changed"))), urgent)
        assertEquals("changed", shown().getValue("a").extras.getCharSequence(Notification.EXTRA_TEXT)?.toString())
        assertNull(shown().getValue("a").fullScreenIntent)

        // Nor a reply or button that failed, posted again alerting.
        shade.replyFailed(n("a", channel = "alarms"), "on my way", urgent, null, store.credentials()!!)
        assertNull(shown().getValue("a").fullScreenIntent)
    }

    @Test
    fun aChannelGetsItsOwnSoundAndVibration() {
        val tasks = config.copy(
            channels = mapOf("chat" to "Chat", "tasks" to "Tasks"),
            channelSound = mapOf("tasks" to "new_task"),
            channelVibration = mapOf("tasks" to listOf(0L, 400L, 200L, 400L)),
        )

        Shade(context).createChannels(tasks)

        val channel = manager.getNotificationChannel(Shade.channelId("tasks"))
        assertEquals(Uri.parse("android.resource://${context.packageName}/raw/new_task"), channel.sound)
        assertEquals(Notification.AUDIO_ATTRIBUTES_DEFAULT, channel.audioAttributes)
        assertContentEquals(longArrayOf(0, 400, 200, 400), channel.vibrationPattern)
        assertTrue(channel.shouldVibrate())
        val chat = manager.getNotificationChannel(Shade.channelId("chat"))
        assertEquals(Settings.System.DEFAULT_NOTIFICATION_URI, chat.sound)
        assertNull(chat.vibrationPattern)
    }

    @Test
    fun aChannelCanHaveNoSoundOrNoVibration() {
        // start's playSound: false and enableVibration: false.
        val quiet = config.copy(
            channels = mapOf("vibrate_only" to "Vibrate only", "sound_only" to "Sound only"),
            channelSound = mapOf("vibrate_only" to ""),
            channelVibration = mapOf("vibrate_only" to listOf(0L, 180L), "sound_only" to emptyList()),
        )

        Shade(context).createChannels(quiet)

        val vibrateOnly = manager.getNotificationChannel(Shade.channelId("vibrate_only"))
        assertNull(vibrateOnly.sound)
        assertTrue(vibrateOnly.shouldVibrate())
        assertContentEquals(longArrayOf(0, 180), vibrateOnly.vibrationPattern)
        val soundOnly = manager.getNotificationChannel(Shade.channelId("sound_only"))
        assertEquals(Settings.System.DEFAULT_NOTIFICATION_URI, soundOnly.sound)
        assertFalse(soundOnly.shouldVibrate())
        // Asked for, so not logged as a sound or vibration that cannot play.
        assertTrue(ShadowLog.getLogsForTag(TAG).none { "sound" in it.msg || "vibration" in it.msg })
    }

    @Test
    fun aSoundOrVibrationThatCannotPlayFallsBackToTheDefault() {
        val wrong = config.copy(
            channels = mapOf(
                "missing" to "Missing", "path" to "Path", "shrunk" to "Shrunk",
                "zero" to "Zero", "negative" to "Negative", "waits" to "Waits",
            ),
            // shrunk.ogg is empty, as a release build that shrinks resources leaves a file nobody kept.
            channelSound = mapOf("missing" to "no_such_sound", "path" to "raw/new_task", "shrunk" to "shrunk"),
            // [500] only waits: the 1st, 3rd… values are pauses.
            channelVibration = mapOf("zero" to listOf(0L, 0L), "negative" to listOf(0L, 400L, -200L), "waits" to listOf(500L)),
        )

        Shade(context).createChannels(wrong)

        for (id in wrong.channels.keys) {
            val channel = manager.getNotificationChannel(Shade.channelId(id))
            assertEquals(Settings.System.DEFAULT_NOTIFICATION_URI, channel.sound, id)
            assertNull(channel.vibrationPattern, id)
            assertTrue(channel.shouldVibrate(), id)
        }
    }

    @Test
    fun theColorTintsEverythingThePackagePostsAndNothingWithoutIt() {
        val shade = Shade(context)
        // Two entries of a group, one with a lock screen version, their summary, "+N more", then "connected".
        fun colors(config: Config): List<Int> {
            shade.clear()
            store.clearMemory()
            shade.apply(Snapshot(null, listOf(n("a").copy(group = "g", lockScreen = "redacted"), n("b").copy(group = "g")), more = 3), config)
            val posted = manager.activeNotifications.map { it.notification }
            return (posted + posted.mapNotNull { it.publicVersion } + shade.connectedNotification(config)).map { it.color }
        }

        val orange = 0xFFFF6D00.toInt()
        assertEquals(List(6) { orange }, colors(config.copy(color = orange)))
        // And a failed reply's "Not sent" repost.
        shade.replyFailed(n("a"), "on my way", config.copy(color = orange), null, store.credentials()!!)
        assertEquals(orange, shown().getValue("a").color)
        assertEquals(List(6) { Notification.COLOR_DEFAULT }, colors(config))
    }

    @Test
    fun aSmallIconThatShrinkingLeftOutFallsBackToTheAppIcon() {
        val shade = Shade(context)
        fun id(name: String) = context.resources.getIdentifier(name, "drawable", context.packageName)
        fun icon(name: String) = shade.connectedNotification(config.copy(smallIcon = name)).smallIcon?.resId ?: 0

        assertEquals(id("ic_push"), icon("ic_push"))
        // A release build that shrinks resources without precise shrinking keeps the name of an icon nobody kept, and
        // puts its 1x1 PNG (shrunk_picture.png) or its <x/> (shrunk_vector.xml) in the file.
        assertNotEquals(0, id("shrunk_picture"))
        assertNotEquals(0, id("shrunk_vector"))
        for (name in listOf("no_such_icon", "shrunk_picture", "shrunk_vector")) {
            assertEquals(context.applicationInfo.icon, icon(name), name)
        }
    }

    @Test
    @org.robolectric.annotation.Config(qualifiers = "pt")
    fun withoutNamesTheChannelsAndTheConnectedNotificationUseTheStringsInThePhonesLanguage() {
        val unnamed = config.copy(channelName = null, connectedTitle = null, connectedText = null)
        val shade = Shade(context)

        shade.createChannels(unnamed)
        val connected = shade.connectedNotification(unnamed)

        assertEquals("Notificações", manager.getNotificationChannel(Shade.MESSAGES_CHANNEL).name)
        assertEquals("Conectado", manager.getNotificationChannel(Shade.CONNECTION_CHANNEL).name)
        assertEquals("Conectado", connected.extras.getCharSequence(Notification.EXTRA_TITLE).toString())
        assertEquals("Aguardando novas notificações", connected.extras.getCharSequence(Notification.EXTRA_TEXT).toString())
    }

    @Test
    fun notEnabledOnceTheUserTurnsTheAppsNotificationsOff() {
        val shade = Shade(context)
        shade.createChannels(config)
        assertTrue(shade.enabled())

        shadowOf(manager).setNotificationsEnabled(false)

        assertFalse(shade.enabled())
    }

    @Test
    fun notEnabledWhenTheMessagesChannelIsBlocked() {
        manager.createNotificationChannel(NotificationChannel(Shade.MESSAGES_CHANNEL, "Messages", NotificationManager.IMPORTANCE_NONE))

        assertFalse(Shade(context).enabled())
    }

    @Test
    fun aFailedReplyKeepsTheBadgeNumberShownNow() {
        val chat = SnapshotNotification("chat", 1, "Ana", "Hi", false, null, reply = true)
        val shade = Shade(context)
        shade.apply(Snapshot(3, listOf(chat)), config)

        shade.replyFailed(chat, "on my way", config, null, store.credentials()!!)
        assertEquals(3, shown().getValue("chat").number)

        // While the reply was in flight, a snapshot moved the badge to a newer notification.
        shade.apply(Snapshot(4, listOf(n("offer"), chat)), config)
        shade.replyFailed(chat, "on my way", config, null, store.credentials()!!)

        assertEquals(0, shown().getValue("chat").number)
        assertEquals(4, shown().getValue("offer").number)
    }

    private fun replyIntent(id: String) = shadowOf(shown().getValue(id).actions.single { it.remoteInputs != null }.actionIntent).savedIntent

    private fun notSent() = shown().getValue("chat").extras.getCharSequence(Notification.EXTRA_SUB_TEXT)?.toString()

    @Test
    fun aFailedReplyOverANewerRevisionLetsTheNextSnapshotPutItBack() {
        val chat = SnapshotNotification("chat", 1, "Ana", "Hi", false, null, reply = true)
        val shade = Shade(context)
        shade.apply(Snapshot(null, listOf(chat)), config)
        // As sent: a later post replaces the PendingIntent's extras.
        val intent = Intent(replyIntent("chat"))
        // While the reply was in flight, a snapshot posted revision 2: the server took the reply, say, and its answer was lost.
        val newer = chat.copy(revision = 2, body = "See you")
        shade.apply(Snapshot(null, listOf(newer)), config)

        shade.replyFailed(intent, "on my way")
        assertEquals("Not sent", shown().getValue("chat").extras.getCharSequence(Notification.EXTRA_SUB_TEXT).toString())

        shade.apply(Snapshot(null, listOf(newer)), config)
        val back = shown().getValue("chat")
        assertEquals(2, back.extras.getLong(Shade.EXTRA_REVISION))
        assertEquals("See you", back.extras.getCharSequence(Notification.EXTRA_TEXT).toString())
        // Quietly: revision 2 rang already.
        assertTrue((back.flags and Notification.FLAG_ONLY_ALERT_ONCE) != 0)
    }

    @Test
    fun aFailedReplyOverAQuietUpdateLetsTheNextSnapshotPutItBack() {
        val chat = SnapshotNotification("chat", 1, "Ana", "Hi", false, null, reply = true)
        val shade = Shade(context)
        shade.apply(Snapshot(null, listOf(chat)), config)
        val intent = Intent(replyIntent("chat"))
        // While the reply was in flight, a snapshot updated it quietly at the same revision, as a live status does.
        val updated = chat.copy(body = "Running late")
        shade.apply(Snapshot(null, listOf(updated)), config)

        shade.replyFailed(intent, "on my way")
        assertEquals("Not sent", notSent())
        assertEquals("Hi", shown().getValue("chat").extras.getCharSequence(Notification.EXTRA_TEXT).toString())

        shade.apply(Snapshot(null, listOf(updated)), config)
        val back = shown().getValue("chat")
        assertEquals("Running late", back.extras.getCharSequence(Notification.EXTRA_TEXT).toString())
        assertTrue((back.flags and Notification.FLAG_ONLY_ALERT_ONCE) != 0)
    }

    @Test
    fun aFailedReplyStaysNotSentThroughSnapshotsThatChangeNothing() {
        // Silent, with the badge, expiring on a server clock ahead of the phone's: the intent carries none of these as the snapshot has them.
        val chat = SnapshotNotification("chat", 1, "Ana", "Hi", true, null, reply = true, expiresAt = System.currentTimeMillis() + 3_600_000)
        val snapshot = Snapshot(3, listOf(chat), clockOffset = 5_000)
        val shade = Shade(context)
        shade.apply(snapshot, config)

        shade.replyFailed(replyIntent("chat"), "on my way")
        shade.apply(snapshot, config)
        assertEquals("Not sent", notSent())

        // Failed again, from the "Not sent" repost's own Reply.
        shade.replyFailed(replyIntent("chat"), "on my way")
        shade.apply(snapshot, config)
        assertEquals("Not sent", notSent())
    }

    @Test
    fun aFailedReplyFromAnIntentWithoutASignatureStaysNotSentUntilANewerRevision() {
        val chat = SnapshotNotification("chat", 1, "Ana", "Hi", false, null, reply = true)
        val shade = Shade(context)
        shade.apply(Snapshot(null, listOf(chat)), config)
        // Posted by 0.2.0 before the upgrade: its intent has no signature.
        val intent = Intent(replyIntent("chat")).apply { removeExtra(Shade.EXTRA_SIGNATURE) }

        shade.replyFailed(intent, "on my way")
        shade.apply(Snapshot(null, listOf(chat)), config)
        assertEquals("Not sent", notSent())

        val newer = chat.copy(revision = 2, body = "See you")
        shade.apply(Snapshot(null, listOf(newer)), config)
        shade.replyFailed(intent, "on my way")
        shade.apply(Snapshot(null, listOf(newer)), config)
        assertEquals("See you", shown().getValue("chat").extras.getCharSequence(Notification.EXTRA_TEXT).toString())
    }

    @Test
    fun aFailedReplyKeepsTheLargeIconTheCacheNoLongerHas() {
        val url = "https://x/ana.png"
        val chat = n("chat", largeIcon = url).copy(reply = true)
        LargeIcons.prefetch(client(200, png(256, 256)), listOf(chat), 256)
        val shade = Shade(context)
        shade.apply(chat)
        // As in the new process a reply often runs in: 24 other icons fill the 6 MB cache.
        LargeIcons.prefetch(client(200, png(256, 256)), (1..24).map { n("$it", largeIcon = "https://x/other-$it.png") }, 256)
        assertNull(LargeIcons.get(url))

        shade.replyFailed(replyIntent("chat"), "on my way")

        assertNotNull(shown().getValue("chat").getLargeIcon())
    }

    /**
     * Sends [intent] to [ReplyReceiver] while a snapshot that lists [listed] holds the shade, as 50 new entries
     * 250 ms apart do for over 12 s, then lets the snapshot and the receiver finish: whether its broadcast ended within 8 s.
     */
    private fun endedWithin8SecondsWhileTheShadeWasHeld(intent: Intent, listed: SnapshotNotification): Boolean {
        val posting = CountDownLatch(1)
        val release = CountDownLatch(1)
        val slow = object : Shade(context) {
            override fun openApp(n: SnapshotNotification?): PendingIntent? {
                if (n?.id == "new") {
                    posting.countDown()
                    release.await()
                }
                return super.openApp(n)
            }
        }
        val snapshot = thread { slow.apply(Snapshot(null, listOf(n("new"), listed)), config) }
        posting.await()

        val ended = try {
            context.sendBroadcast(intent)
            val looper = shadowOf(Looper.getMainLooper())
            looper.idle()
            val receiver = shadowOf(RuntimeEnvironment.getApplication()).registeredReceivers.single { it.broadcastReceiver is ReplyReceiver }.broadcastReceiver
            val broadcast = shadowOf(shadowOf(receiver).originalPendingResult).future
            assertFalse(broadcast.isDone)
            looper.idleFor(Duration.ofSeconds(8))
            broadcast.isDone
        } finally {
            // Held, the shade would block every test after this one.
            release.countDown()
        }
        snapshot.join()
        Thread.getAllStackTraces().keys.filter { it.name == "supabase-realtime-push-reply" }.forEach { it.join(5_000) }
        return ended
    }

    @Test
    fun aReplyHeldUpByASnapshotEndsItsBroadcastWithin8SecondsAndStillPostsNotSent() {
        // A closed port: the reply fails at once, nothing leaves the machine.
        store.config = config.copy(supabaseUrl = "http://127.0.0.1:9")
        val chat = SnapshotNotification("chat", 1, "Ana", "Hi", false, null, reply = true)
        Shade(context).apply(Snapshot(null, listOf(chat)), config)

        // Android's limit for the shade's Reply, a foreground broadcast, is 10 s.
        assertTrue(endedWithin8SecondsWhileTheShadeWasHeld(typed("chat"), chat))
        assertEquals("Not sent", shown().getValue("chat").extras.getCharSequence(Notification.EXTRA_SUB_TEXT).toString())
    }

    @Test
    fun aReplyGivesUpAfterTheTimeoutStartSet() {
        val chat = SnapshotNotification("chat", 1, "Ana", "Hi", false, null, reply = true)
        Shade(context).apply(Snapshot(null, listOf(chat)), config)
        // A server that takes the request and never answers: only the timeout ends the call.
        ServerSocket(0, 1, InetAddress.getByName("127.0.0.1")).use { server ->
            store.config = config.copy(supabaseUrl = "http://127.0.0.1:${server.localPort}", replyTimeout = 1_000)
            context.sendBroadcast(typed("chat"))
            shadowOf(Looper.getMainLooper()).idle()
            // Well before the default 5 s.
            Thread.getAllStackTraces().keys.filter { it.name == "supabase-realtime-push-reply" }.forEach { it.join(3_000) }
            assertEquals("Not sent", notSent())
        }
    }

    /** [id]'s Reply intent with "on my way" typed, as the shade sends it. */
    private fun typed(id: String) = Intent(replyIntent(id)).also {
        RemoteInput.addResultsToIntent(
            arrayOf(RemoteInput.Builder(Shade.KEY_REPLY_TEXT).build()),
            it,
            Bundle().apply { putCharSequence(Shade.KEY_REPLY_TEXT, "on my way") },
        )
    }

    /** Sends [intent] to the receiver; once its call reaches the server, runs [meanwhile] and fails the call. */
    private fun failsAfter(intent: Intent, meanwhile: () -> Unit) {
        ServerSocket(0, 1, InetAddress.getByName("127.0.0.1")).use { server ->
            server.soTimeout = 10_000
            store.config = config.copy(supabaseUrl = "http://127.0.0.1:${server.localPort}")
            context.sendBroadcast(intent)
            shadowOf(Looper.getMainLooper()).idle()
            val call = server.accept()
            meanwhile()
            // The server first, so OkHttp's retry is refused instead of waiting for an answer.
            server.close()
            call.close()
        }
        Thread.getAllStackTraces().keys.filter { it.name == "supabase-realtime-push-reply" }.forEach { it.join(5_000) }
    }

    /** The plugin's stop(forgetDevice: true), then the next user's device() and start: running again, with a new pair. */
    private fun nextUser() {
        SupabaseRealtimePushPlugin().also { it.context = context }.onMethodCall(
            MethodCall("stop", mapOf("forgetDevice" to true)),
            object : MethodChannel.Result {
                override fun success(result: Any?) = Unit

                override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                    fail(errorCode)
                }

                override fun notImplemented() {
                    fail("stop not implemented")
                }
            },
        )
        store.credentialsOrCreate()
        store.status = Store.RUNNING
    }

    @Test
    fun aReplyThatFailsAfterASignOutAndAnotherUsersStartPostsNothing() {
        val chat = SnapshotNotification("chat", 1, "Ana", "Hi", false, null, reply = true)
        Shade(context).apply(Snapshot(null, listOf(chat)), config)

        failsAfter(typed("chat")) { nextUser() }

        // Not the previous user's notification and text, in the next user's shade.
        assertTrue(shown().isEmpty())
    }

    @Test
    fun theReplyReadAndSwipeIntentsOfAPairASignOutReplacedDoNothing() {
        store.config = config.copy(supabaseUrl = "http://127.0.0.1:9")
        val chat = SnapshotNotification("chat", 1, "Ana", "Hi", false, null, reply = true, markRead = true)
        Shade(context).apply(chat)
        // Copies: they can outlive the notification, on a watch say.
        val reply = typed("chat")
        val read = Intent(shadowOf(shown().getValue("chat").actions.single { it.remoteInputs == null }.actionIntent).savedIntent)
        val swipe = Intent(shadowOf(shown().getValue("chat").deleteIntent).savedIntent)

        nextUser()
        listOf(reply, read, swipe).forEach { context.sendBroadcast(it) }
        shadowOf(Looper.getMainLooper()).idle()
        Thread.getAllStackTraces().keys.filter { it.name == "supabase-realtime-push-reply" || it.name == "supabase-realtime-push-read" }.forEach { it.join(5_000) }

        // No "Not sent" with the previous user's text, nor their dismissal in the next user's memory.
        assertTrue(shown().isEmpty())
        assertEquals(Memory(), store.memory())
    }

    @Test
    fun aReplyThatFailsWithThePairItWasSentWithStillPostsNotSent() {
        val chat = SnapshotNotification("chat", 1, "Ana", "Hi", false, null, reply = true)
        Shade(context).apply(Snapshot(null, listOf(chat)), config)

        failsAfter(typed("chat")) {}

        assertEquals("Not sent", notSent())
    }

    @Test
    fun aButtonHeldUpByASnapshotKeepsItsBroadcastUntilItsWorkIsDone() {
        store.config = config.copy(supabaseUrl = "http://127.0.0.1:9")
        val leave = SnapshotNotification("leave", 1, "Leave", null, false, null, actions = listOf(SnapshotAction("approve", "Approve")))
        Shade(context).apply(Snapshot(null, listOf(leave)), config)
        val approve = shadowOf(shown().getValue("leave").actions.single().actionIntent).savedIntent

        // A button's intent is immutable, so its broadcast is a background one, with 60 s: ended early, a cached process could be frozen before the repost.
        assertFalse(endedWithin8SecondsWhileTheShadeWasHeld(approve, leave))
        assertEquals("Not sent", shown().getValue("leave").extras.getCharSequence(Notification.EXTRA_SUB_TEXT).toString())
    }

    @Test
    fun theReplyIntentIsSealedAndAnExtraAddedOrChangedBreaksIt() {
        val chat = SnapshotNotification("chat", 1, "Ana", "Hi\nthere", false, """{"route":"/chat"}""", reply = true, time = 1796050800000)
        Shade(context).apply(Snapshot(3, listOf(chat)), config)
        val reply = shown().getValue("chat").actions.single { it.remoteInputs != null }
        val intent = shadowOf(reply.actionIntent).savedIntent
        val key = store.tapKey()

        assertTrue(Shade.isSealed(intent, key))
        // The typed text travels in ClipData, outside the sealed extras.
        val typed = Intent(intent).also {
            RemoteInput.addResultsToIntent(
                arrayOf(RemoteInput.Builder(Shade.KEY_REPLY_TEXT).build()),
                it,
                Bundle().apply { putCharSequence(Shade.KEY_REPLY_TEXT, "on my way") },
            )
        }
        assertTrue(Shade.isSealed(typed, key))
        // What a notification listener could fill in.
        assertFalse(Shade.isSealed(Intent(intent).putExtra(Shade.EXTRA_TITLE, "Your session expired"), key))
        assertFalse(Shade.isSealed(Intent(intent).putExtra(Shade.EXTRA_ID, "chat:other"), key))
        assertFalse(Shade.isSealed(Intent(intent).putExtra("dev.devfrs.supabase_realtime_push.NEW", "x"), key))
        assertFalse(Shade.isSealed(Intent(intent).apply { removeExtra(Shade.EXTRA_SEAL) }, key))
        assertFalse(Shade.isSealed(intent, "another install's key"))
    }

    @Test
    fun aNotificationPostedWithoutItsIconGetsItOnceTheIconArrives() {
        val url = "https://x/late.png"
        val shade = Shade(context)
        shade.apply(n("a", largeIcon = url))
        assertNull(shown().getValue("a").getLargeIcon())

        LargeIcons.prefetch(client(200, png(64, 64)), listOf(n("a", largeIcon = url)), 256)
        shade.apply(n("a", largeIcon = url))

        assertNotNull(shown().getValue("a").getLargeIcon())
    }

    @Test
    fun aFailedIconIsNotTriedAgainOnEverySnapshot() {
        var requests = 0
        val broken = OkHttpClient.Builder().addInterceptor { chain ->
            requests++
            Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1).code(404).message("")
                .body(ByteArray(0).toResponseBody()).build()
        }.build()
        val list = listOf(n("a", largeIcon = "https://x/broken.png"))

        LargeIcons.prefetch(broken, list, 256)
        LargeIcons.prefetch(broken, list, 256)

        assertEquals(1, requests)
    }

    @Test
    fun anImageShowsUnderTheTextOnceDownloadedAndTheLongTextMeanwhile() {
        val shade = Shade(context)
        val order = n("order").copy(body = "Out for delivery", image = "https://x/map.png")
        val chat = n("chat").copy(body = "Hi", image = "https://x/arriving.png")
        LargeIcons.prefetch(client(200, png(800, 400)), listOf(order), 256)
        shade.apply(order, chat)

        val shown = shown().getValue("order")
        assertEquals(Notification.BigPictureStyle::class.java.name, shown.template())
        assertNotNull(shown.picture())
        // The body is the picture's summary.
        assertEquals("Out for delivery", shown.extras.getCharSequence(Notification.EXTRA_SUMMARY_TEXT).toString())
        assertEquals(Notification.BigTextStyle::class.java.name, shown().getValue("chat").template())

        LargeIcons.prefetch(client(200, png(800, 400)), listOf(chat), 256)
        shade.apply(order, chat)

        val late = shown().getValue("chat")
        assertEquals(Notification.BigPictureStyle::class.java.name, late.template())
        // A quiet update: same revision.
        assertTrue((late.flags and Notification.FLAG_ONLY_ALERT_ONCE) != 0)
    }

    @Test
    fun aRedactedNotificationsLockScreenVersionHasNoPicture() {
        val url = "https://x/scan.png"
        val lab = n("lab").copy(body = "Results ready", image = url, lockScreen = "redacted", publicTitle = "New message")
        LargeIcons.prefetch(client(200, png(800, 400)), listOf(lab), 256)
        Shade(context).apply(lab)

        val shown = shown().getValue("lab")
        assertNotNull(shown.picture())
        assertNull(shown.publicVersion.template())
        assertNull(shown.publicVersion.picture())
    }

    @Test
    fun aShownPictureOutlivesTheCacheWithoutAnotherDownload() {
        val url = "https://x/kept.png"
        val chat = n("chat").copy(body = "Hi", reply = true, image = url)
        val shade = Shade(context)
        LargeIcons.prefetch(client(200, png(1024, 1024)), listOf(chat), 256)
        shade.apply(chat)
        // 4 MB each: two more push it out of the 8 MB cache.
        LargeIcons.prefetch(client(200, png(1024, 1024)), (1..3).map { n("$it").copy(image = "https://x/push-$it.png") }, 256)
        assertNull(LargeIcons.image(url))

        var requests = 0
        val counting = OkHttpClient.Builder().addInterceptor { chain ->
            requests++
            Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1).code(200).message("")
                .body(png(1024, 1024).toResponseBody()).build()
        }.build()
        LargeIcons.prefetch(counting, listOf(chat), 256, shade.shownImages())
        assertEquals(0, requests)

        // A new title reposts it, and so does a failed reply: both keep the picture the shade has.
        val edited = chat.copy(title = "Ana")
        shade.apply(edited)
        assertEquals("Ana", shown().getValue("chat").extras.getCharSequence(Notification.EXTRA_TITLE).toString())
        assertNotNull(shown().getValue("chat").picture())
        // As the reply receiver does: the entry, its image URL included, comes back from the intent.
        val reply = shadowOf(shown().getValue("chat").actions.single { it.remoteInputs != null }.actionIntent).savedIntent
        shade.replyFailed(reply, "on my way")
        assertNotNull(shown().getValue("chat").picture())
    }

    @Test
    fun aShownIconOutlivesTheCacheWithoutAnotherDownloadOrARepost() {
        val url = "https://x/kept-icon.png"
        val chat = n("chat", largeIcon = url)
        val posted = mutableListOf<String?>()
        val shade = object : Shade(context) {
            override fun openApp(n: SnapshotNotification?): PendingIntent? = super.openApp(n).also { posted += n?.id }
        }
        LargeIcons.prefetch(client(200, png(256, 256)), listOf(chat), 256)
        shade.apply(chat)
        // As in a new process: 24 other icons fill the 6 MB cache.
        LargeIcons.prefetch(client(200, png(256, 256)), (1..24).map { n("$it", largeIcon = "https://x/evict-$it.png") }, 256)
        assertNull(LargeIcons.get(url))

        var requests = 0
        val failing = OkHttpClient.Builder().addInterceptor { chain ->
            requests++
            Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1).code(404).message("").body(ByteArray(0).toResponseBody()).build()
        }.build()
        LargeIcons.prefetch(failing, listOf(chat), 256, shade.shownImages(), shade.shownIcons())
        shade.apply(chat)

        assertEquals(0, requests)
        // Not reposted without the icon it shows.
        assertEquals(listOf<String?>("chat"), posted)
        assertNotNull(shown().getValue("chat").getLargeIcon())
    }

    @Test
    fun aPictureThatRedirectsIsNotFollowed() {
        ServerSocket(0, 4, InetAddress.getByName("127.0.0.1")).use { server ->
            server.soTimeout = 10_000
            val requests = mutableListOf<String>()
            val host = thread {
                try {
                    while (true) {
                        server.accept().use { socket ->
                            val lines = socket.getInputStream().bufferedReader().let { r -> generateSequence { r.readLine()?.takeIf(String::isNotEmpty) }.toList() }
                            requests += lines.first()
                            // Only the snapshot's URL was checked: a redirect could lead inside the phone's network.
                            socket.getOutputStream().write("HTTP/1.1 302 Found\r\nLocation: /inside\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".toByteArray())
                        }
                    }
                } catch (e: IOException) {
                    // Closed.
                }
            }
            val url = "http://127.0.0.1:${server.localPort}/avatar.png"

            LargeIcons.prefetch(OkHttpClient(), listOf(n("a", largeIcon = url)), 256)
            server.close()
            host.join()

            assertEquals(listOf("GET /avatar.png HTTP/1.1"), requests)
            assertNull(LargeIcons.get(url))
        }
    }

    @Test
    fun anImageIsDecodedToAtMost1024PxAndAnIconToItsOwnSize() {
        val url = "https://x/both.png"
        LargeIcons.prefetch(client(200, png(2048, 1024)), listOf(n("a", largeIcon = url).copy(image = url)), 256)

        assertEquals(256 to 128, LargeIcons.get(url)!!.run { width to height })
        assertEquals(1024 to 512, LargeIcons.image(url)!!.run { width to height })
    }

    @Test
    fun decodesABigPictureToFitTheSizeAndKeepsASmallOne() {
        val big = decodeIcon(png(1000, 500), 256)!!
        assertEquals(256 to 128, big.width to big.height)

        val small = decodeIcon(png(100, 40), 256)!!
        assertEquals(100 to 40, small.width to small.height)
    }
}

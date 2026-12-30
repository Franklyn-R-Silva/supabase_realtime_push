package dev.devfrs.supabase_realtime_push

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ContentResolver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.drawable.Icon
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.SystemClock
import android.util.Log
import androidx.annotation.RequiresApi
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.app.PendingIntentCompat
import androidx.core.app.Person
import androidx.core.app.RemoteInput
import androidx.core.content.pm.ShortcutInfoCompat
import androidx.core.content.pm.ShortcutManagerCompat
import androidx.core.content.res.ResourcesCompat
import androidx.core.graphics.drawable.IconCompat
import androidx.core.os.BundleCompat
import okio.ByteString.Companion.encodeUtf8
import org.json.JSONObject
import java.security.MessageDigest
import java.util.concurrent.atomic.AtomicLong
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

/** The package's notifications in the system shade: the snapshot ones and the "connected" one. */
internal open class Shade(private val context: Context) {
    companion object {
        const val MESSAGES_CHANNEL = "supabase_realtime_push_messages"
        const val CONNECTION_CHANNEL = "supabase_realtime_push_connection"
        const val MORE_CHANNEL = "supabase_realtime_push_more"

        /** Every snapshot notification uses this id; its snapshot id is the tag. */
        const val NOTIFICATION_ID = 0x52_50_01
        const val CONNECTED_ID = 0x52_50_02

        /** The "+N more" summary: no tag, so [shown] and reconciling never see it. */
        const val MORE_ID = 0x52_50_03

        /** A group's summary, tagged with the group: never [NOTIFICATION_ID], so never an entry. */
        const val GROUP_ID = 0x52_50_04

        const val ACTION_TAP = "dev.devfrs.supabase_realtime_push.TAP"
        const val ACTION_DISMISS = "dev.devfrs.supabase_realtime_push.DISMISS"
        const val ACTION_REPLY = "dev.devfrs.supabase_realtime_push.REPLY"
        const val ACTION_READ = "dev.devfrs.supabase_realtime_push.READ"
        const val EXTRA_ID = "dev.devfrs.supabase_realtime_push.ID"
        const val EXTRA_REVISION = "dev.devfrs.supabase_realtime_push.REVISION"
        const val EXTRA_DATA = "dev.devfrs.supabase_realtime_push.DATA"
        const val EXTRA_KEY = "dev.devfrs.supabase_realtime_push.KEY"
        const val EXTRA_TITLE = "dev.devfrs.supabase_realtime_push.TITLE"
        const val EXTRA_BODY = "dev.devfrs.supabase_realtime_push.BODY"
        const val EXTRA_CHANNEL = "dev.devfrs.supabase_realtime_push.CHANNEL"
        /** Like [EXTRA_IMAGE]: on a posted notification, set only when its icon is there; on the reply intent, the URL. */
        const val EXTRA_LARGE_ICON = "dev.devfrs.supabase_realtime_push.LARGE_ICON"
        const val EXTRA_TIME = "dev.devfrs.supabase_realtime_push.TIME"
        const val EXTRA_LOCK_SCREEN = "dev.devfrs.supabase_realtime_push.LOCK_SCREEN"
        const val EXTRA_PUBLIC_TITLE = "dev.devfrs.supabase_realtime_push.PUBLIC_TITLE"
        const val EXTRA_MARK_READ = "dev.devfrs.supabase_realtime_push.MARK_READ"
        const val EXTRA_GROUP = "dev.devfrs.supabase_realtime_push.GROUP"
        const val EXTRA_EXPIRES_AT = "dev.devfrs.supabase_realtime_push.EXPIRES_AT"
        const val EXTRA_PROGRESS_VALUE = "dev.devfrs.supabase_realtime_push.PROGRESS_VALUE"
        const val EXTRA_PROGRESS_MAX = "dev.devfrs.supabase_realtime_push.PROGRESS_MAX"
        const val EXTRA_PROGRESS_INDETERMINATE = "dev.devfrs.supabase_realtime_push.PROGRESS_INDETERMINATE"
        const val EXTRA_ONGOING = "dev.devfrs.supabase_realtime_push.ONGOING"
        const val EXTRA_REPLY = "dev.devfrs.supabase_realtime_push.REPLY"
        const val EXTRA_ACTIONS = "dev.devfrs.supabase_realtime_push.ACTIONS"
        const val EXTRA_SENDER = "dev.devfrs.supabase_realtime_push.SENDER"
        const val EXTRA_CONVERSATION_TITLE = "dev.devfrs.supabase_realtime_push.CONVERSATION_TITLE"

        /** On an action button's intent, the tapped action's id; null on the Reply intent. */
        const val EXTRA_ACTION = "dev.devfrs.supabase_realtime_push.ACTION"

        /** On a posted notification, set only when its picture is there; on the reply intent, the URL. */
        const val EXTRA_IMAGE = "dev.devfrs.supabase_realtime_push.IMAGE"

        /** On the reply intent, the memory's [signature] of what the notification showed when posted, for [replyFailed]. */
        const val EXTRA_SIGNATURE = "dev.devfrs.supabase_realtime_push.SIGNATURE"

        const val EXTRA_SEAL = "dev.devfrs.supabase_realtime_push.SEAL"

        // shortcut: the values of Manifest.permission.POST_PROMOTED_NOTIFICATIONS and Notification.EXTRA_REQUEST_PROMOTED_ONGOING,
        // public API 36.1 that compileSdk 36 lacks; switch to the constants when compileSdk reaches 36.1.
        private const val POST_PROMOTED_NOTIFICATIONS = "android.permission.POST_PROMOTED_NOTIFICATIONS"
        const val EXTRA_REQUEST_PROMOTED_ONGOING = "android.requestPromotedOngoing"

        /** What a file in `res/raw` can be named, without its extension. */
        private val RAW_NAME = Regex("[a-z0-9_]+")

        /** The RemoteInput result key: what the user typed. */
        const val KEY_REPLY_TEXT = "dev.devfrs.supabase_realtime_push.REPLY_TEXT"

        /**
         * One owner of the shade at a time: the snapshot thread posts while a swipe or a tap
         * records a dismissal on the main thread. Without it, a swipe landing mid-apply was
         * reposted at once.
         */
        internal val LOCK = Any()

        /** Numbers each snapshot read, before it starts: the service's and the watch's without it can overlap. */
        internal val reads = AtomicLong()

        /** The number of the last read applied. Guarded by [LOCK]. */
        internal var lastRead = 0L

        /**
         * Android silently drops updates of a shown notification past 5 per second per app,
         * and the memory would then call them posted. Posts 250 ms apart stay under it.
         */
        private const val POST_GAP_MS = 250L
        private var lastPostAt = 0L // guarded by LOCK

        /** Prefixed, so a channel id given to `start` never takes over one the app created itself. */
        fun channelId(id: String) = "$MESSAGES_CHANNEL.$id"

        /** Prefixed: NotificationCompat puts each silent notification without a group in one named "silent". */
        fun groupKey(group: String) = "supabase_realtime_push.group.$group"

        /**
         * A conversation's shortcut. Prefixed, so it never replaces one of the app's own; hashed, as Android cuts
         * a shortcut id past 1000 characters and an entry's id has no limit.
         */
        fun shortcutId(id: String) = "supabase_realtime_push.conversation.${id.encodeUtf8().sha256().hex()}"

        /**
         * The Reply intent is mutable, so whoever holds it (any app with notification access) can add or
         * change its extras. This HMAC, keyed by the per-install [Store.tapKey], covers every extra of ours
         * but the seal and the typed text, sorted by key. Keys and values are quoted, so a newline in a
         * body cannot move text from one extra to another.
         */
        @Suppress("DEPRECATION") // Bundle.get: the one getter that reads an extra of any type.
        fun seal(extras: Bundle?, key: String): ByteArray {
            val text = extras?.keySet().orEmpty()
                .filter { it.startsWith("dev.devfrs.supabase_realtime_push.") && it != EXTRA_SEAL && it != KEY_REPLY_TEXT }
                .sorted()
                .joinToString("\n") { "${JSONObject.quote(it)}=${extras?.get(it)?.toString()?.let(JSONObject::quote) ?: "null"}" }
            val mac = Mac.getInstance("HmacSHA256").apply { init(SecretKeySpec(key.toByteArray(), "HmacSHA256")) }
            return mac.doFinal(text.toByteArray())
        }

        /** False when an extra was added or changed after [seal], or the seal is missing. */
        fun isSealed(intent: Intent, key: String): Boolean = try {
            MessageDigest.isEqual(seal(intent.extras, key), intent.getByteArrayExtra(EXTRA_SEAL))
        } catch (e: RuntimeException) {
            // An extra that does not even unparcel (a class this app lacks) is not ours either.
            false
        }
    }

    private val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
    private val store = Store(context)

    /**
     * Updating an existing channel changes its name; Android keeps its sound and importance, and only lowers
     * the importance of a channel the user never changed. A channel dropped from `channels` is deleted;
     * listing it again brings it back with the user's settings.
     */
    fun createChannels(config: Config?) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        fun messages(id: String, name: String, importance: Int = NotificationManager.IMPORTANCE_HIGH) =
            NotificationChannel(id, name, importance).apply { enableVibration(true) }
        manager.createNotificationChannel(messages(MESSAGES_CHANNEL, config?.channelName ?: context.getString(R.string.supabase_realtime_push_channel)))
        config?.channels?.forEach { (id, name) ->
            val importance = config.channelImportance[id] ?: NotificationManager.IMPORTANCE_HIGH
            // Urgent, MAX here, is a HIGH channel: Android uses nothing above it.
            val channel = messages(channelId(id), name, importance.coerceAtMost(NotificationManager.IMPORTANCE_HIGH))
            // Android keeps it only for an app with Do Not Disturb access (README "Urgent notifications").
            if (importance == NotificationManager.IMPORTANCE_MAX) channel.setBypassDnd(true)
            if (muted(id, config)) channel.setSound(null, null)
            sound(id, config)?.let { channel.setSound(it, Notification.AUDIO_ATTRIBUTES_DEFAULT) }
            if (still(id, config)) channel.enableVibration(false)
            vibration(id, config)?.let(channel::setVibrationPattern)
            manager.createNotificationChannel(channel)
        }
        if (config != null) {
            manager.notificationChannels
                .filter {
                    // A conversation's own channel, which Android 11+ makes once the user changes its settings, follows its parent.
                    val id = (if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) it.parentChannelId else null) ?: it.id
                    id.startsWith("$MESSAGES_CHANNEL.") && id.removePrefix("$MESSAGES_CHANNEL.") !in config.channels
                }
                .forEach { manager.deleteNotificationChannel(it.id) }
        }
        val connection = NotificationChannel(CONNECTION_CHANNEL, config?.connectedTitle ?: context.getString(R.string.supabase_realtime_push_connected_title), NotificationManager.IMPORTANCE_LOW)
            .apply { setShowBadge(false) }
        manager.createNotificationChannel(connection)
        // Quiet, below the messages, and out of the launcher badge, which counts each notification of a channel that shows it.
        val more = NotificationChannel(MORE_CHANNEL, context.getString(R.string.supabase_realtime_push_more_channel), NotificationManager.IMPORTANCE_LOW)
            .apply { setShowBadge(false) }
        manager.createNotificationChannel(more)
    }

    /**
     * False when the user turned off the app's notifications (on Android 13+, also the permission not granted)
     * or its messages channel. The service keeps running either way. Never prompts.
     */
    fun enabled(): Boolean {
        if (!NotificationManagerCompat.from(context).areNotificationsEnabled()) return false
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return true
        return manager.getNotificationChannel(MESSAGES_CHANNEL)?.importance != NotificationManager.IMPORTANCE_NONE
    }

    fun connectedNotification(config: Config?): Notification =
        NotificationCompat.Builder(context, CONNECTION_CHANNEL)
            .setSmallIcon(smallIcon(config))
            .setColor(config?.color ?: NotificationCompat.COLOR_DEFAULT)
            .setContentTitle(config?.connectedTitle ?: context.getString(R.string.supabase_realtime_push_connected_title))
            .setContentText(config?.connectedText ?: context.getString(R.string.supabase_realtime_push_connected_text))
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .setShowWhen(false)
            .setSilent(true)
            .setContentIntent(openApp(null))
            .build()

    /**
     * What [apply] did. [delivered]: what it posted at a revision new to this phone, for [sendReceipts]: not quiet updates,
     * nor reposts after a reboot. [silenced]: the ids that would have alerted but for `onScreen: silent`, for Dart.
     */
    data class Applied(val delivered: List<SnapshotNotification> = emptyList(), val silenced: Set<String> = emptySet())

    /** [credentials]: the pair the snapshot was read with. */
    fun apply(snapshot: Snapshot, config: Config, credentials: Credentials): Applied = synchronized(LOCK) {
        // A stop() that ran while this snapshot was in flight wins, and so does a sign-out and another user's start.
        if (store.status != Store.RUNNING || store.credentials() != credentials) return Applied()
        createChannels(config)
        // An icon not downloaded yet leaves its URL out of the signature: posted without it now, posted
        // again (quietly, same revision) once a later snapshot has it. An image too, with BigTextStyle meanwhile.
        // Unless the shade shows that picture already: a repost takes it from there.
        val iconed = shownIcons()
        val pictured = shownImages()
        val ready = snapshot.copy(
            notifications = snapshot.notifications.map { n ->
                if (n.largeIcon != null && LargeIcons.get(n.largeIcon) == null && iconed[n.id] != n.largeIcon) n.copy(largeIcon = null) else n
            }.map { n ->
                if (n.image != null && LargeIcons.image(n.image) == null && pictured[n.id] != n.image) n.copy(image = null) else n
            },
        )
        val memory = store.memory()
        // `onScreen: silent`: the app alerts on its own while on screen, from Dart's `snapshots`.
        val quiet = config.silentOnScreen && Focus.onScreen
        val shown = shown()
        val focus = Focus.current()
        val serverNow = System.currentTimeMillis() + snapshot.clockOffset
        val plan = reconcile(ready, shown, memory, focus, serverNow, quiet)
        // What `onScreen: alert` would ring for in the same snapshot: the app alerts for it now.
        val silenced = if (!quiet) emptySet() else {
            reconcile(ready, shown, memory, focus, serverNow).post.filter { it.alert }.map { it.notification.id }.toSet()
        }
        for (id in plan.cancel) manager.cancel(id, NOTIFICATION_ID)
        val now = System.currentTimeMillis()
        val delivered = mutableListOf<SnapshotNotification>()
        // A decreasing `when` keeps the snapshot's order among what is posted together, first on top.
        plan.post.forEachIndexed { i, post ->
            // A stop() waiting on the lock gets in within one gap.
            if (i > 0 && (store.status != Store.RUNNING || store.credentials() != credentials)) return Applied()
            val n = post.notification
            // Every revision listed before is remembered in alerted, silent or not.
            if (notify(post, config, now - i, clockOffset = snapshot.clockOffset, posted = signature(post)) &&
                n.revision > (memory.alerted[n.id] ?: Long.MIN_VALUE)
            ) {
                delivered += n
            }
        }
        store.saveMemory(plan.memory)
        more(snapshot.more, config, quiet)
        summaries(ready.notifications.filter { it.id in plan.memory.posted }.mapNotNull { it.group }.groupingBy { it }.eachCount(), config)
        Log.d(TAG, "shade: ${plan.post.size} posted, ${plan.cancel.size} removed")
        Applied(delivered, silenced)
    }

    /** The app now shows [id] on screen: its notification leaves the shade at once. */
    fun focused(id: String) = synchronized(LOCK) {
        manager.cancel(id, NOTIFICATION_ID)
        leftAlone(id)
    }

    /** [id] timed out: no dismissal, so a later `expiresAt` at the same revision brings it back. */
    fun expired(id: String) = synchronized(LOCK) { leftAlone(id) }

    /**
     * The user swiped [id] away, or tapped it, while it showed [revision]. [credentials]: the pair a call sent before
     * this went out with; the next user's memory, after a sign-out during it, is left alone.
     */
    fun dismissed(id: String, revision: Long, credentials: Credentials? = null): Unit = synchronized(LOCK) {
        if (credentials != null && store.credentials() != credentials) return
        val memory = store.memory()
        // Never backwards: a late swipe of an old revision must not undo a newer one.
        store.saveMemory(memory.copy(dismissed = memory.dismissed + (id to maxOf(revision, memory.dismissed[id] ?: Long.MIN_VALUE))))
        // A snapshot applied between the gesture and this call may have reposted it; a newer revision stays.
        val newer = manager.activeNotifications.any {
            it.id == NOTIFICATION_ID && it.tag == id && it.notification.extras.getLong(EXTRA_REVISION, Long.MIN_VALUE) > revision
        }
        if (!newer) {
            manager.cancel(id, NOTIFICATION_ID)
            leftAlone(id)
        }
    }

    /**
     * The reply typed under [n], or the action tapped on it ([text] empty), did not reach the server.
     * Posted again, alerting, with "Not sent" in the header, the text under it and its actions to try
     * again. Posted even if a snapshot removed or changed [n] meanwhile: the next snapshot takes it away or
     * puts the change back, the text is not lost silently. Not if [n] expired meanwhile: it is removed, as
     * reconciling does. [posted]: the intent's [EXTRA_SIGNATURE]. [credentials]: the pair the call was sent with.
     * [reason]: why the app's function refused it ([refusal]), shown after "Not sent".
     */
    fun replyFailed(n: SnapshotNotification, text: CharSequence, config: Config, posted: String?, credentials: Credentials, reason: String? = null): Unit = synchronized(LOCK) {
        // After stop(), or a sign-out and another user's start during the call, nothing of the previous user's goes back in the shade.
        if (store.status != Store.RUNNING || store.credentials() != credentials) return
        // On the phone's clock, as the Reply intent keeps it. Reposted, it would alert and vanish at once.
        if ((n.expiresAt ?: Long.MAX_VALUE) <= System.currentTimeMillis()) {
            manager.cancel(n.id, NOTIFICATION_ID)
            return
        }
        val shown = manager.activeNotifications.firstOrNull { it.id == NOTIFICATION_ID && it.tag == n.id }?.notification
        // The badge rides on one notification, and a snapshot may have moved it while the reply was in flight: keep what shows now.
        val badge = shown?.number?.takeIf { it > 0 }
        // A snapshot changed it while the reply was in flight, a newer revision or a quiet update of the same one:
        // forgetting what was posted makes the next snapshot put that back over this older content.
        val memory = store.memory()
        // A 0.2.0 intent, still in the shade after the upgrade, has no signature: only a newer revision shows a change.
        val shownRevision = shown?.extras?.getLong(EXTRA_REVISION, Long.MIN_VALUE) ?: Long.MIN_VALUE
        val changed = if (posted == null) shownRevision > n.revision else memory.posted[n.id] != posted
        if (changed) store.saveMemory(memory.copy(posted = memory.posted - n.id))
        // What this repost shows is what [posted] describes, so a failure from its own intents compares the same way.
        notify(Post(n, alert = true, badge = badge), config, System.currentTimeMillis(), unsent = text, posted = posted, reason = reason)
    }

    fun clear() = synchronized(LOCK) {
        for (id in shown()) manager.cancel(id, NOTIFICATION_ID)
        manager.cancel(MORE_ID)
        for (s in manager.activeNotifications.filter { it.id == GROUP_ID }) manager.cancel(s.tag, GROUP_ID)
    }

    private fun shown(): Set<String> =
        manager.activeNotifications.filter { it.id == NOTIFICATION_ID && it.tag != null }.map { it.tag }.toSet()

    /** By id, the image whose picture each shown notification has: Android keeps it, no download or cache needed. */
    fun shownImages(): Map<String, String> = shownUrls(EXTRA_IMAGE)

    /** Likewise the large icon. */
    fun shownIcons(): Map<String, String> = shownUrls(EXTRA_LARGE_ICON)

    private fun shownUrls(extra: String): Map<String, String> = manager.activeNotifications
        .filter { it.id == NOTIFICATION_ID && it.tag != null }
        .mapNotNull { s -> s.notification.extras.getString(extra)?.let { s.tag to it } }
        .toMap()

    /** The picture of [image] that [id] shows already. */
    private fun shownPicture(id: String, image: String): Bitmap? = manager.activeNotifications
        .firstOrNull { it.id == NOTIFICATION_ID && it.tag == id && it.notification.extras.getString(EXTRA_IMAGE) == image }
        ?.let { BundleCompat.getParcelable(it.notification.extras, Notification.EXTRA_PICTURE, Bitmap::class.java) }

    /** The large icon [id] shows now: a repost needs it once the cache no longer has it. */
    private fun shownIcon(id: String): Icon? = manager.activeNotifications
        .firstOrNull { it.id == NOTIFICATION_ID && it.tag == id }?.notification?.getLargeIcon()

    /**
     * One summary for each group of two or more [sizes] (entries shown, by group): Android 7+ bundles a
     * group only under one. Like "+N more": no text, no number, never alerting, and its tap opens the
     * app with no tap for Dart. Nothing in it changes, so a shown one is left alone.
     */
    private fun summaries(sizes: Map<String, Int>, config: Config) {
        val shown = manager.activeNotifications.filter { it.id == GROUP_ID }.map { it.tag }.toSet()
        // Cancelling a summary cancels its entries too: it stays while one is left, which Android then shows alone.
        for (group in shown - sizes.keys) manager.cancel(group, GROUP_ID)
        for (group in sizes.filterValues { it >= 2 }.keys - shown) {
            if (store.status != Store.RUNNING) return
            notify(group, GROUP_ID) {
                NotificationCompat.Builder(context, MORE_CHANNEL)
                    .setSmallIcon(smallIcon(config))
                    .setColor(config.color ?: NotificationCompat.COLOR_DEFAULT)
                    .setGroup(groupKey(group))
                    .setGroupSummary(true)
                    .setGroupAlertBehavior(NotificationCompat.GROUP_ALERT_CHILDREN)
                    .setPriority(NotificationCompat.PRIORITY_LOW)
                    .setShowWhen(false)
                    .setSilent(true)
                    .setContentIntent(openApp(null))
                    .build()
            }
        }
    }

    /** [id] left the shade: a summary with no entry left would show on its own, an empty notification. */
    private fun leftAlone(id: String) {
        val active = manager.activeNotifications
        val groups = active.filter { it.id == NOTIFICATION_ID && it.tag != id }.mapNotNull { it.notification.group }.toSet()
        for (s in active.filter { it.id == GROUP_ID && groupKey(it.tag) !in groups }) manager.cancel(s.tag, GROUP_ID)
    }

    /**
     * One quiet "+[count] more" for what the snapshot left out, without the badge number. It opens the
     * app with no tap for Dart, and a swipe hides it until the next snapshot. [quiet]: only one already shown is updated.
     */
    private fun more(count: Int, config: Config, quiet: Boolean) {
        if (count <= 0) {
            manager.cancel(MORE_ID)
            return
        }
        val title = context.getString(R.string.supabase_realtime_push_more, count)
        val shown = manager.activeNotifications.filter { it.id == MORE_ID }
        // Reposting an unchanged one would only count against Android's 5 updates per second.
        val unchanged = shown.any { it.notification.extras.getCharSequence(Notification.EXTRA_TITLE)?.toString() == title }
        if (unchanged || quiet && shown.isEmpty() || store.status != Store.RUNNING) return
        notify(null, MORE_ID) {
            NotificationCompat.Builder(context, MORE_CHANNEL)
                .setSmallIcon(smallIcon(config))
                .setColor(config.color ?: NotificationCompat.COLOR_DEFAULT)
                .setContentTitle(title)
                .setPriority(NotificationCompat.PRIORITY_LOW)
                .setShowWhen(false)
                .setSilent(true)
                .setContentIntent(openApp(null))
                .build()
        }
    }

    private fun notify(post: Post, config: Config, `when`: Long, unsent: CharSequence? = null, clockOffset: Long = 0, posted: String?, reason: String? = null) =
        notify(post.notification.id, NOTIFICATION_ID) { build(post, config, `when`, unsent, clockOffset, posted, reason) }

    /** `false` when it could not be built or Android refused it. */
    private fun notify(tag: String?, id: Int, make: () -> Notification): Boolean {
        val posted = try {
            // Built in the try, intents included: one entry that threw out of apply skipped saveMemory, and the rest re-alerted on every snapshot.
            val notification = make()
            // Only background threads post (the snapshot's and a reply's), so the wait never blocks the main thread.
            val wait = lastPostAt + POST_GAP_MS - SystemClock.elapsedRealtime()
            if (wait > 0) Thread.sleep(wait)
            manager.notify(tag, id, notification)
            true
        } catch (e: SecurityException) {
            Log.w(TAG, "notification not posted: no permission")
            false
        } catch (e: RuntimeException) {
            // An intent or the notification too big for the binder, say. Never which one: its id or title can name a person.
            Log.w(TAG, "notification not posted: ${e.javaClass.simpleName}")
            false
        }
        lastPostAt = SystemClock.elapsedRealtime()
        return posted
    }

    private fun build(post: Post, config: Config, `when`: Long, unsent: CharSequence?, clockOffset: Long, posted: String?, reason: String?): Notification {
        val n = post.notification
        val declared = n.channel?.takeIf { it in config.channels }
        val importance = declared?.let { config.channelImportance[it] } ?: NotificationManager.IMPORTANCE_HIGH
        val channel = declared?.let(::channelId) ?: MESSAGES_CHANNEL
        val picture = n.image?.let { LargeIcons.image(it) ?: shownPicture(n.id, it) }
        // Likewise the icon: a reply's receiver often runs in a new process, whose cache is empty.
        val icon = n.largeIcon?.let { LargeIcons.get(it)?.let(Icon::createWithBitmap) ?: shownIcon(n.id) }
        val builder = NotificationCompat.Builder(context, channel)
            .setSmallIcon(smallIcon(config))
            .setColor(config.color ?: NotificationCompat.COLOR_DEFAULT)
            .setLargeIcon(icon)
            .setContentTitle(n.title)
            .setContentText(n.body)
            .setStyle(
                if (picture != null) NotificationCompat.BigPictureStyle().bigPicture(picture).setSummaryText(n.body)
                else n.body?.let { NotificationCompat.BigTextStyle().bigText(it) },
            )
            // Before Android 8 the priority stands in for the channel's importance.
            .setPriority(
                when (importance) {
                    NotificationManager.IMPORTANCE_LOW -> NotificationCompat.PRIORITY_LOW
                    NotificationManager.IMPORTANCE_DEFAULT -> NotificationCompat.PRIORITY_DEFAULT
                    NotificationManager.IMPORTANCE_MAX -> NotificationCompat.PRIORITY_MAX
                    else -> NotificationCompat.PRIORITY_HIGH
                },
            )
            // Android sorts the shade by `when`: entries with a time follow it, not the snapshot's order.
            .setWhen(n.time ?: `when`)
            .setShowWhen(n.time != null)
            .setAutoCancel(true)
            .setContentIntent(openApp(n))
            .setDeleteIntent(onDismiss(n, clockOffset))
            .setGroup(n.group?.let(::groupKey))
            .setOngoing(n.ongoing)
            // A late dismissal of an older revision reads it to leave this one shown.
            .addExtras(
                Bundle().apply {
                    putLong(EXTRA_REVISION, n.revision)
                    if (picture != null) putString(EXTRA_IMAGE, n.image)
                    if (icon != null) putString(EXTRA_LARGE_ICON, n.largeIcon)
                },
            )
            // Alerting re-alerts an already shown notification; anything else is a quiet update,
            // also when it is new to the shade (after a reboot, say).
            .setOnlyAlertOnce(!post.alert)
            .setSilent(!post.alert)
        // Before Android 8 the notification, not the channel, carries sound and vibration.
        if (post.alert && importance != NotificationManager.IMPORTANCE_LOW) {
            var defaults = NotificationCompat.DEFAULT_ALL
            // A default flag would play the phone's sound or vibration in place of the channel's own.
            // Android 8+ takes them from the channel: no need to open the file for each notification.
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
                if (declared != null && muted(declared, config)) defaults = defaults and NotificationCompat.DEFAULT_SOUND.inv()
                if (declared != null && still(declared, config)) defaults = defaults and NotificationCompat.DEFAULT_VIBRATE.inv()
                declared?.let { sound(it, config) }?.let {
                    builder.setSound(it)
                    defaults = defaults and NotificationCompat.DEFAULT_SOUND.inv()
                }
                declared?.let { vibration(it, config) }?.let {
                    builder.setVibrate(it)
                    defaults = defaults and NotificationCompat.DEFAULT_VIBRATE.inv()
                }
            }
            builder.setDefaults(defaults)
        }
        if (importance == NotificationManager.IMPORTANCE_MAX) {
            // Do Not Disturb lets alarms through by default, unlike a channel's bypass, which needs its access.
            builder.setCategory(NotificationCompat.CATEGORY_ALARM)
            // Not a tap, which would dismiss it and stop its sound; nor on a quiet update, nor on a failed reply's repost, which
            // the user is already on and the snapshot may no longer list. The app opts in, as Google Play reviews it.
            if (post.alert && unsent == null && context.declares(Manifest.permission.USE_FULL_SCREEN_INTENT)) builder.setFullScreenIntent(openApp(null), true)
        }
        // In place of the style above, with the same title, actions and the rest.
        n.sender?.let { conversation(n, it, icon, n.time ?: `when`, builder) }
        post.badge?.let { builder.setNumber(it) }
        // Set on a conversation too, though Android draws no bar in its template.
        n.progress?.let { builder.setProgress(it.max, it.value, it.indeterminate) }
        // A live status asks to be a Live Update (top of the lock screen, a status bar chip) when the app may post
        // one; Android before 16 QPR2 ignores the request. A conversation never asks: its style cannot be promoted.
        if (n.ongoing && n.progress != null && n.sender == null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.BAKLAVA &&
            context.checkSelfPermission(POST_PROMOTED_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED && canPromote()
        ) {
            builder.addExtras(Bundle().apply { putBoolean(EXTRA_REQUEST_PROMOTED_ONGOING, true) })
        }
        // Android 8+. Built just before posting, on the server's clock; 0 would mean no timeout at all.
        n.expiresAt?.let { builder.setTimeoutAfter((it - System.currentTimeMillis() - clockOffset).coerceAtLeast(1)) }
        // Android shows 3 actions. In this order, past 3: Mark as read is left out first, then the last buttons.
        val room = if (n.reply) 2 else 3
        if (n.reply) builder.addAction(replyAction(n, clockOffset, posted))
        for (button in n.actions.take(room)) builder.addAction(replyAction(n, clockOffset, posted, button))
        if (n.markRead && n.actions.size < room) builder.addAction(readAction(n))
        when (n.lockScreen) {
            "hidden" -> builder.setVisibility(NotificationCompat.VISIBILITY_SECRET)
            // Always a public version, even without a title: Android's own stand-in may show the content title.
            // No progress bar either: how far along it is says something about it.
            "redacted" -> builder.setVisibility(NotificationCompat.VISIBILITY_PRIVATE).setPublicVersion(
                NotificationCompat.Builder(context, channel)
                    .setSmallIcon(smallIcon(config))
                    .setColor(config.color ?: NotificationCompat.COLOR_DEFAULT)
                    .setContentTitle(n.publicTitle)
                    // Its own `when` is the time of each repost, not of the notification.
                    .setShowWhen(false)
                    .build(),
            )
        }
        if (unsent != null) {
            val header = if (reason == null) context.getString(R.string.supabase_realtime_push_reply_failed)
            else context.getString(R.string.supabase_realtime_push_reply_refused, reason)
            builder.setSubText(header).setRemoteInputHistory(arrayOf(unsent).takeIf { unsent.isNotEmpty() })
        }
        return builder.build()
    }

    /**
     * [n] as a conversation (contract §3): [sender]'s latest message, and a long-lived shortcut, which Android 11+
     * needs to show it in the Conversations section. Pushed before the post, when Android looks the shortcut up;
     * past the app's limit `pushDynamicShortcut` drops the lowest-ranked one.
     */
    private fun conversation(n: SnapshotNotification, sender: String, icon: Icon?, time: Long, builder: NotificationCompat.Builder) {
        val person = Person.Builder().setName(sender).setIcon(icon?.let { IconCompat.createFromIcon(context, it) }).build()
        builder.setStyle(
            // The user needs a name too: Android shows it on their own messages, such as a reply "Not sent".
            NotificationCompat.MessagingStyle(Person.Builder().setName(context.getString(R.string.supabase_realtime_push_you)).build())
                .setConversationTitle(n.conversationTitle)
                .setGroupConversation(n.conversationTitle != null)
                .addMessage(n.body.orEmpty(), time, person),
        )
        // No Conversations section before Android 11: a shortcut would only list the person in the launcher's menu.
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return
        // A shortcut needs an intent. Without a launch activity, a conversation outside that section.
        val launch = context.packageManager.getLaunchIntentForPackage(context.packageName) ?: return
        val shortcut = ShortcutInfoCompat.Builder(context, shortcutId(n.id))
            .setShortLabel(n.conversationTitle ?: sender)
            .setPerson(person)
            .setIntent(launch)
            // Long-lived, and a LocusId of its id, which setShortcutInfo gives the notification too.
            .setIsConversation()
            .build()
        try {
            ShortcutManagerCompat.pushDynamicShortcut(context, shortcut)
        } catch (e: RuntimeException) {
            // Posted all the same, outside that section, rather than not at all.
            Log.w(TAG, "conversation shortcut not pushed: ${e.javaClass.simpleName}")
        }
        builder.setShortcutInfo(shortcut)
    }

    /** The user lets the app post Live Updates. Open for tests: Robolectric does not fake it. */
    @RequiresApi(Build.VERSION_CODES.BAKLAVA)
    protected open fun canPromote(): Boolean = manager.canPostPromotedNotifications()

    /**
     * Opens the launch activity; with [n], as a tap the plugin hands to Dart. No intent data:
     * Flutter's deep linking would read it as a route. Open for a test that makes one entry's
     * intent fail, as the binder does on a device for one too big.
     */
    protected open fun openApp(n: SnapshotNotification?): PendingIntent? {
        val launch = context.packageManager.getLaunchIntentForPackage(context.packageName) ?: return null
        // Not `?.component`: CodeQL reads the null of a safe call as a component that may be missing, the intent as implicit.
        val intent = Intent().setComponent(launch.component).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
        if (n != null) {
            intent.setAction(ACTION_TAP)
                .putExtra(EXTRA_KEY, store.tapKey())
                .putExtra(EXTRA_ID, n.id)
                .putExtra(EXTRA_REVISION, n.revision)
                .putExtra(EXTRA_DATA, n.data)
            // The identifier makes each id its own PendingIntent.
            // shortcut: before Android 10 two ids with the same hashCode share one tap intent; rare, so left as is.
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) intent.identifier = n.id
        }
        return PendingIntent.getActivity(
            context,
            n?.id?.hashCode() ?: CONNECTED_ID,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }

    private fun onDismiss(n: SnapshotNotification, clockOffset: Long): PendingIntent = PendingIntent.getBroadcast(
        context,
        0,
        Intent(context, DismissReceiver::class.java)
            .setAction(ACTION_DISMISS)
            // The data makes each id its own PendingIntent; extras do not count.
            .setData(Uri.fromParts("supabase-realtime-push", n.id, null))
            // A swipe of the previous pair's notification is not the next user's dismissal.
            .putExtra(EXTRA_KEY, store.tapKey())
            .putExtra(EXTRA_ID, n.id)
            .putExtra(EXTRA_REVISION, n.revision)
            // On the phone's clock.
            .apply { n.expiresAt?.let { putExtra(EXTRA_EXPIRES_AT, it - clockOffset) } },
        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
    )

    /**
     * Reply, or with [button] one of the snapshot's action buttons (contract §11). Carries what
     * [replyFailed] needs to post [n] again, in case a snapshot removed it meanwhile, sealed ([seal])
     * because the Reply intent is mutable. A button's is not, and is sealed too: same receiver, same check.
     */
    private fun replyAction(n: SnapshotNotification, clockOffset: Long, posted: String?, button: SnapshotAction? = null): NotificationCompat.Action {
        val label = button?.title ?: context.getString(R.string.supabase_realtime_push_reply)
        val intent = Intent(context, ReplyReceiver::class.java)
            .setAction(ACTION_REPLY)
            // The data makes each (id, action) pair its own PendingIntent; extras do not count.
            .setData(Uri.fromParts("supabase-realtime-push", n.id, button?.id))
            .putExtra(EXTRA_ACTION, button?.id)
            .putExtra(EXTRA_ID, n.id)
            .putExtra(EXTRA_REVISION, n.revision)
            .putExtra(EXTRA_TITLE, n.title)
            .putExtra(EXTRA_BODY, n.body)
            .putExtra(EXTRA_DATA, n.data)
            .putExtra(EXTRA_CHANNEL, n.channel)
            .putExtra(EXTRA_LARGE_ICON, n.largeIcon)
            .putExtra(EXTRA_IMAGE, n.image)
            // The "Not sent" repost stays as private as the original.
            .putExtra(EXTRA_LOCK_SCREEN, n.lockScreen)
            .putExtra(EXTRA_PUBLIC_TITLE, n.publicTitle)
            // Or the "Not sent" repost loses "Mark as read", and reconciling, which sees no change, never brings it back.
            .putExtra(EXTRA_MARK_READ, n.markRead)
            // Likewise, or the repost leaves its group.
            .putExtra(EXTRA_GROUP, n.group)
            .putExtra(EXTRA_ONGOING, n.ongoing)
            // And its Reply and buttons: a failed action reposts them too.
            .putExtra(EXTRA_REPLY, n.reply)
            .putExtra(EXTRA_ACTIONS, actionsJson(n.actions))
            .putExtra(EXTRA_SENDER, n.sender)
            .putExtra(EXTRA_CONVERSATION_TITLE, n.conversationTitle)
            .putExtra(EXTRA_SIGNATURE, posted)
        n.time?.let { intent.putExtra(EXTRA_TIME, it) }
        n.progress?.let {
            intent.putExtra(EXTRA_PROGRESS_VALUE, it.value).putExtra(EXTRA_PROGRESS_MAX, it.max).putExtra(EXTRA_PROGRESS_INDETERMINATE, it.indeterminate)
        }
        // On the phone's clock: replyFailed posts without the snapshot's clock offset.
        n.expiresAt?.let { intent.putExtra(EXTRA_EXPIRES_AT, it - clockOffset) }
        // Last, over every extra above. Mutable for Reply, or the system cannot add the typed text: the
        // explicit component stops a redirect, the seal a changed extra. A button needs no fill-in.
        intent.putExtra(EXTRA_SEAL, seal(intent.extras, store.tapKey()))
        val pending = PendingIntentCompat.getBroadcast(context, 0, intent, PendingIntent.FLAG_UPDATE_CURRENT, button == null)
        val action = NotificationCompat.Action.Builder(0, label, pending)
            // Someone holding the locked phone must not reply, or approve, as its owner.
            .setAuthenticationRequired(true)
        if (button == null) action.addRemoteInput(RemoteInput.Builder(KEY_REPLY_TEXT).setLabel(label).build())
        return action.build()
    }

    private fun readAction(n: SnapshotNotification): NotificationCompat.Action {
        val intent = Intent(context, ReadReceiver::class.java)
            .setAction(ACTION_READ)
            // The data makes each id its own PendingIntent; extras do not count.
            .setData(Uri.fromParts("supabase-realtime-push", n.id, null))
            .putExtra(EXTRA_KEY, store.tapKey())
            .putExtra(EXTRA_ID, n.id)
            .putExtra(EXTRA_REVISION, n.revision)
        val read = PendingIntent.getBroadcast(context, 0, intent, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        return NotificationCompat.Action.Builder(0, context.getString(R.string.supabase_realtime_push_mark_read), read).build()
    }

    private fun smallIcon(config: Config?): Int {
        val name = config?.smallIcon ?: return context.applicationInfo.icon
        val res = context.resources
        val id = res.getIdentifier(name, "drawable", context.packageName)
            .takeIf { it != 0 } ?: res.getIdentifier(name, "mipmap", context.packageName)
        // Nor a placeholder: shrinking resources without precise shrinking keeps the name of an icon nobody kept, with a
        // 1x1 PNG, an <x/> or an empty file: a dot in the status bar, or an icon it cannot load, which drops the
        // notification or crashes the app.
        val found = id != 0 && try {
            val size = BitmapFactory.Options().apply { inJustDecodeBounds = true; inScaled = false }
            BitmapFactory.decodeResource(res, id, size)
            // The status bar loads it the same way. A vector is no bitmap: its width here is -1.
            ResourcesCompat.getDrawable(res, id, null) != null && size.outWidth != 1
        } catch (e: Exception) {
            // Resources.NotFoundException: the <x/>, or a file only in a folder whose qualifiers this phone does not match.
            false
        }
        if (!found) Log.w(TAG, "small icon '$name' not found, using the app icon")
        return if (found) id else context.applicationInfo.icon
    }

    /** `start`'s `playSound: false`, sent as an empty sound name. */
    private fun muted(id: String, config: Config) = config.channelSound[id] == ""

    /** `start`'s `enableVibration: false`, sent as an empty pattern. */
    private fun still(id: String, config: Config) = config.channelVibration[id]?.isEmpty() == true

    /** The [channels][Config.channels] id's own sound, or null for the default, also when `res/raw` has no such file. */
    private fun sound(id: String, config: Config): Uri? {
        val name = config.channelSound[id]?.takeIf { it.isNotEmpty() } ?: return null
        val res = context.resources
        // A bare name only: getIdentifier also finds "raw/new_task", which the URI below would not play.
        val raw = if (RAW_NAME.matches(name)) res.getIdentifier(name, "raw", context.packageName) else 0
        // Not empty either: a release build that shrinks resources empties a file nobody kept, and the channel would keep that silence.
        val found = raw != 0 && try {
            res.openRawResource(raw).use { it.read() >= 0 }
        } catch (e: Exception) {
            // Resources.NotFoundException: a file only in a folder whose qualifiers this phone does not match.
            false
        }
        if (!found) {
            Log.w(TAG, "sound '$name' not found in res/raw, using the default sound")
            return null
        }
        // By name, not resource id: the channel keeps this URI, and ids change from one build to the next.
        return Uri.parse("${ContentResolver.SCHEME_ANDROID_RESOURCE}://${context.packageName}/raw/$name")
    }

    /** The id's own vibration pattern, or null for the default, also for one Android would not play. */
    private fun vibration(id: String, config: Config): LongArray? {
        val pattern = config.channelVibration[id]?.takeIf { it.isNotEmpty() } ?: return null
        // Android waits for the 1st, 3rd… value and vibrates for the 2nd, 4th…: [500] never vibrates.
        if (pattern.any { it < 0 } || pattern.filterIndexed { i, _ -> i % 2 == 1 }.none { it > 0 }) {
            Log.w(TAG, "vibration of channel '$id' has a negative value or no 'on' value above 0, using the default vibration")
            return null
        }
        return pattern.toLongArray()
    }
}

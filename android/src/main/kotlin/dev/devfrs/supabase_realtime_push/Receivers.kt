package dev.devfrs.supabase_realtime_push

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.core.app.RemoteInput
import org.json.JSONArray
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.concurrent.thread

/**
 * Brings the service back after a reboot and after an app update. Installing an update
 * kills the process, service included, and START_STICKY does not survive a new APK.
 * Both broadcasts may start a foreground service from the background, and remoteMessaging
 * is not among the types Android 15 forbids from BOOT_COMPLETED. A background one may not
 * start (`foregroundService: false`, not exempt): the watch then reads the snapshot without it.
 * A quick boot action is taken where it arrives, with no promise: Android 8+ may not deliver it to a manifest
 * receiver, and on Android 12+ it allows no foreground service, so a non-exempt app gets the watch.
 */
internal class BootReceiver : BroadcastReceiver() {
    companion object {
        /** What the manifest's filter lists: phones with a fast power-on send a quick boot action in place of BOOT_COMPLETED. */
        val ACTIONS = setOf(
            Intent.ACTION_BOOT_COMPLETED,
            Intent.ACTION_MY_PACKAGE_REPLACED,
            "android.intent.action.QUICKBOOT_POWERON",
            "com.htc.intent.action.QUICKBOOT_POWERON",
        )
    }

    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action !in ACTIONS) return
        if (Store(context).status != Store.RUNNING) return
        try {
            RealtimePushService.start(context)
        } catch (e: Exception) {
            Log.w(TAG, "service not restarted after ${intent.action}: ${e.javaClass.simpleName}")
            // A reboot clears alarms.
            RealtimePushService.scheduleWatch(context)
        }
    }
}

/**
 * The periodic watch. The service takes it when Android lets it start (in the foreground, exempt,
 * or the app on screen); otherwise, the app closed and the service gone, this reads the snapshot.
 */
internal class WatchReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (Store(context).status != Store.RUNNING) return
        try {
            context.startService(Intent(context, RealtimePushService::class.java).setAction(RealtimePushService.ACTION_WATCH))
            return
        } catch (e: IllegalStateException) {
            // Not allowed from the background (BackgroundServiceStartNotAllowedException on Android 12+).
        }
        val pending = goAsync()
        thread(name = "supabase-realtime-push-watch") {
            try {
                RealtimePushService.readWithoutService(context)
            } finally {
                pending.finish()
            }
        }
    }
}

/** The user swiped a notification away: it stays away until its revision grows. */
internal class DismissReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        // From before stop(forgetDevice: true): the previous user's.
        if (intent.getStringExtra(Shade.EXTRA_KEY) != Store(context).tapKey()) return
        val id = intent.getStringExtra(Shade.EXTRA_ID) ?: return
        val revision = intent.getLongExtra(Shade.EXTRA_REVISION, Long.MIN_VALUE)
        // Off the main thread: it waits for a snapshot being posted, which can take seconds.
        val pending = goAsync()
        thread {
            try {
                // Android sends this for a timeout too.
                if (intent.getLongExtra(Shade.EXTRA_EXPIRES_AT, Long.MAX_VALUE) <= System.currentTimeMillis()) {
                    Shade(context).expired(id)
                } else {
                    Shade(context).dismissed(id, revision)
                }
            } finally {
                pending.finish()
            }
        }
    }
}

/**
 * The user replied, or tapped one of the snapshot's buttons, in the shade (contract §9, §11). Sent off
 * the main thread; Android keeps a reply's spinner until the notification is posted again or removed,
 * so both outcomes do one of those.
 */
internal class ReplyReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        // Anyone holding the mutable intent can change its extras: a title and body this app would post as its own.
        if (!Shade.isSealed(intent, Store(context).tapKey())) {
            Log.w(TAG, "reply intent not ours")
            return
        }
        val action = intent.getStringExtra(Shade.EXTRA_ACTION)
        // A button carries no text: empty, the "Not sent" repost shows none.
        val text = if (action != null) "" else RemoteInput.getResultsFromIntent(intent)?.getCharSequence(Shade.KEY_REPLY_TEXT) ?: return
        val n = repliedTo(intent) ?: return
        val pending = goAsync()
        val finished = AtomicBoolean()
        val finish = Runnable { if (finished.compareAndSet(false, true)) pending.finish() }
        // The shade sends a Reply as a foreground broadcast: past 10 s Android calls the app not responding and,
        // without the service, kills it, the repost with it. The call takes at most 7 s, but the shade can be held
        // longer by a snapshot being posted; the broadcast then ends here, and the service or the watch posting
        // that snapshot keeps the process alive for the repost. A button's broadcast has 60 s: it ends with its work.
        if (action == null) Handler(Looper.getMainLooper()).postDelayed(finish, 8_000)
        thread(name = "supabase-realtime-push-reply") {
            try {
                val store = Store(context)
                // Missing only after stop(forgetDevice: true), which also cleared the shade: nothing to send or show.
                val config = store.config ?: return@thread
                val credentials = store.credentials() ?: return@thread
                val shade = Shade(context)
                // Sent counts as a dismissal, like a tap: the user has read it, and the next snapshot would put it back.
                val answer = if (action != null) {
                    sendReply(actionRequest(config, credentials, n.id, action), actionHttp, what = "action")
                } else {
                    sendReply(replyRequest(config, credentials, n.id, text.toString()), replyHttp(config.replyTimeout))
                }
                if (answer.sent) {
                    shade.dismissed(n.id, n.revision, credentials)
                } else {
                    shade.replyFailed(n, text, config, intent.getStringExtra(Shade.EXTRA_SIGNATURE), credentials, answer.reason)
                }
            } catch (e: Exception) {
                Log.w(TAG, "reply not handled: ${e.javaClass.simpleName}")
            } finally {
                finish.run()
            }
        }
    }
}

/** The notification a Reply or button intent was built for, as [Shade.replyFailed] posts it again; `null` without its id or title. */
internal fun repliedTo(intent: Intent): SnapshotNotification? {
    return SnapshotNotification(
        id = intent.getStringExtra(Shade.EXTRA_ID) ?: return null,
        revision = intent.getLongExtra(Shade.EXTRA_REVISION, Long.MIN_VALUE),
        title = intent.getStringExtra(Shade.EXTRA_TITLE) ?: return null,
        body = intent.getStringExtra(Shade.EXTRA_BODY),
        silent = false,
        data = intent.getStringExtra(Shade.EXTRA_DATA),
        reply = intent.getBooleanExtra(Shade.EXTRA_REPLY, false),
        channel = intent.getStringExtra(Shade.EXTRA_CHANNEL),
        largeIcon = intent.getStringExtra(Shade.EXTRA_LARGE_ICON),
        time = intent.getLongExtra(Shade.EXTRA_TIME, 0).takeIf { intent.hasExtra(Shade.EXTRA_TIME) },
        lockScreen = intent.getStringExtra(Shade.EXTRA_LOCK_SCREEN),
        publicTitle = intent.getStringExtra(Shade.EXTRA_PUBLIC_TITLE),
        markRead = intent.getBooleanExtra(Shade.EXTRA_MARK_READ, false),
        expiresAt = intent.getLongExtra(Shade.EXTRA_EXPIRES_AT, 0).takeIf { intent.hasExtra(Shade.EXTRA_EXPIRES_AT) },
        image = intent.getStringExtra(Shade.EXTRA_IMAGE),
        group = intent.getStringExtra(Shade.EXTRA_GROUP),
        progress = Progress(
            intent.getIntExtra(Shade.EXTRA_PROGRESS_VALUE, 0),
            intent.getIntExtra(Shade.EXTRA_PROGRESS_MAX, 0),
            intent.getBooleanExtra(Shade.EXTRA_PROGRESS_INDETERMINATE, false),
        ).takeIf { intent.hasExtra(Shade.EXTRA_PROGRESS_MAX) },
        ongoing = intent.getBooleanExtra(Shade.EXTRA_ONGOING, false),
        actions = parseActions(intent.getStringExtra(Shade.EXTRA_ACTIONS)?.let { JSONArray(it) }),
        sender = intent.getStringExtra(Shade.EXTRA_SENDER),
        conversationTitle = intent.getStringExtra(Shade.EXTRA_CONVERSATION_TITLE),
    )
}

/**
 * The user tapped "Mark as read" (contract §10). It leaves the shade at once, like a swipe, then
 * the server reads it on every device. A failure is only logged: the dismissal stays, as a swipe's does.
 */
internal class ReadReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        // From before stop(forgetDevice: true): not the next user's to dismiss or read.
        if (intent.getStringExtra(Shade.EXTRA_KEY) != Store(context).tapKey()) return
        val id = intent.getStringExtra(Shade.EXTRA_ID) ?: return
        val revision = intent.getLongExtra(Shade.EXTRA_REVISION, Long.MIN_VALUE)
        val pending = goAsync()
        thread(name = "supabase-realtime-push-read") {
            try {
                Shade(context).dismissed(id, revision)
                val store = Store(context)
                // Missing only after stop(forgetDevice: true): no device left to read it for.
                val config = store.config ?: return@thread
                val credentials = store.credentials() ?: return@thread
                sendRead(readRequest(config, credentials, id))
            } catch (e: Exception) {
                Log.w(TAG, "read not handled: ${e.javaClass.simpleName}")
            } finally {
                pending.finish()
            }
        }
    }
}

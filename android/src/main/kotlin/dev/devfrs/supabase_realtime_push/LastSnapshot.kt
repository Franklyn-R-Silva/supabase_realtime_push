package dev.devfrs.supabase_realtime_push

import android.os.Handler
import android.os.Looper

/**
 * The last snapshot the shade applied, for Dart's `snapshots` and `lastSnapshot` (contract §6). In
 * memory only, never on disk: it is what the notifications say. The service runs in the app
 * process, so the plugin of every attached engine listens here.
 */
internal object LastSnapshot {
    private var value: Map<String, Any?>? = null
    private val listeners = mutableSetOf<(Map<String, Any?>) -> Unit>()

    @Synchronized
    fun get(): Map<String, Any?>? = value

    /** [listener] gets each snapshot applied from now on, on the main thread. */
    @Synchronized
    fun listen(listener: (Map<String, Any?>) -> Unit) {
        listeners += listener
    }

    @Synchronized
    fun unlisten(listener: (Map<String, Any?>) -> Unit) {
        listeners -= listener
    }

    /**
     * Called once the shade applied [snapshot], read with [credentials]. The map Dart gets, or null once a stop() set the
     * status or a sign-out replaced the pair. [silenced]: the ids `onScreen: silent` kept from alerting ([Shade.Applied]),
     * flagged for the listeners and the returned map only: [get] keeps them unflagged.
     */
    @Synchronized
    fun applied(snapshot: Snapshot, store: Store, credentials: Credentials, silenced: Set<String> = emptySet()): Map<String, Any?>? {
        // Under the lock clear() takes: a stop() sets the status before it clears, so its clear wins.
        if (store.status != Store.RUNNING || store.credentials() != credentials) return null
        fun build(flagged: Set<String>) = mapOf(
            "badge" to snapshot.badge,
            "notifications" to snapshot.notifications.map {
                // `silencedOnScreen` only when true: without `onScreen: silent` the key never appears.
                mapOf("id" to it.id, "revision" to it.revision, "title" to it.title, "body" to it.body, "data" to it.data, "silent" to it.silent) +
                    (if (it.id in flagged) mapOf("silencedOnScreen" to true) else emptyMap())
            },
        )
        // lastSnapshot() is read again later, after a relaunch say: the app alerted for these already.
        value = build(emptySet())
        val map = build(silenced)
        val main = Handler(Looper.getMainLooper())
        // A stop() may come before the post: what it cleared must not reach Dart after it.
        for (listener in listeners) main.post { if (get() != null) listener(map) }
        return map
    }

    @Synchronized
    fun clear() {
        value = null
    }
}

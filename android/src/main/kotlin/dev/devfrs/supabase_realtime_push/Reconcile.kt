package dev.devfrs.supabase_realtime_push

import okio.ByteString.Companion.encodeUtf8
import org.json.JSONArray

internal data class Post(val notification: SnapshotNotification, val alert: Boolean, val badge: Int?)

/** What one snapshot does to the shade, and what to remember afterwards. */
internal data class Plan(val cancel: Set<String>, val post: List<Post>, val memory: Memory)

/**
 * Everything a posted notification shows or carries; equal signatures need no repost. Hashed: it is saved in
 * SharedPreferences, which Auto Backup copies, and must not hold what the notification says.
 */
internal fun signature(post: Post): String = post.notification.run {
    // progress as text: Android's JSONArray turns an object it does not know into null, the JVM tests' into its fields.
    JSONArray(listOf(revision, title, body, silent, data, post.badge, reply, channel, largeIcon, time, markRead, lockScreen, publicTitle, expiresAt, image, group, progress?.toString(), ongoing, actionsJson(actions), sender, conversationTitle)).toString()
        .encodeUtf8().sha256().hex()
}

/**
 * Contract §4 as a pure function.
 *
 * Only what is new, changed or missing from the shade is posted: Android drops updates past
 * 5 per second per app, so reposting every notification on every snapshot lost changes.
 *
 * @param shown ids this package has in the shade now.
 * @param focus the id the user is looking at in the app: kept out of the shade, and its revision
 *   remembered as alerted, so it comes back quietly once the user leaves that screen.
 * @param now the server's clock: an entry whose `expiresAt` has passed is skipped, and cancelled if shown.
 * @param quiet the app is on screen with `onScreen: silent`: only what [shown] has is posted, and nothing alerts.
 *   Every revision is still remembered as alerted, so the rest comes back quietly once the app leaves the screen.
 */
internal fun reconcile(snapshot: Snapshot, shown: Set<String>, memory: Memory, focus: String? = null, now: Long = System.currentTimeMillis(), quiet: Boolean = false): Plan {
    val wanted = snapshot.notifications
        .filter { n -> n.id != focus && (!quiet || n.id in shown) && (n.expiresAt ?: Long.MAX_VALUE) > now && memory.dismissed[n.id]?.let { n.revision > it } ?: true }
        .fitting()
        .mapIndexed { i, n ->
            Post(
                notification = n,
                alert = !quiet && !n.silent && (memory.alerted[n.id]?.let { n.revision > it } ?: true),
                // Launchers that show a number add up every notification's, so only one carries the badge.
                badge = if (i == 0) snapshot.badge else null,
            )
        }
    val signatures = wanted.associate { it.notification.id to signature(it) }
    val listed = snapshot.notifications.associateBy { it.id }
    return Plan(
        cancel = shown - signatures.keys,
        post = wanted.filter { it.alert || it.notification.id !in shown || memory.posted[it.notification.id] != signatures[it.notification.id] },
        memory = Memory(
            // Every listed id remembers its revision, alerted or not: un-silencing or
            // reposting after a reboot must not ring for something already seen.
            alerted = (memory.alerted + listed.mapValues { (id, n) -> maxOf(n.revision, memory.alerted[id] ?: Long.MIN_VALUE) })
                .capped(listed.keys),
            // A dismissal ends only when its id comes back with a higher revision.
            dismissed = memory.dismissed.filter { (id, r) -> listed[id]?.let { it.revision <= r } ?: true }.capped(listed.keys),
            posted = signatures,
        ),
    )
}

/** Android refuses a package's posts past this many, without an error (`MAX_PACKAGE_NOTIFICATIONS`). */
private const val MAX_PACKAGE_NOTIFICATIONS = 50

/**
 * The first entries that fit in [MAX_PACKAGE_NOTIFICATIONS] with a summary for each group, the "connected"
 * notification, "+N more" and the bundle Android makes of ungrouped ones.
 * shortcut: the app's own notifications count too and get no room; count the shade's others if apps mix both.
 */
private fun List<SnapshotNotification>.fitting(): List<SnapshotNotification> {
    var room = MAX_PACKAGE_NOTIFICATIONS - 3
    val groups = mutableSetOf<String>()
    return takeWhile { n ->
        // The first of a group keeps room for its summary, which stays while one entry of the group is left.
        room -= if (n.group != null && groups.add(n.group)) 2 else 1
        room >= 0
    }
}

/** How many ids that left the snapshot the memory keeps, besides the listed ones. */
internal const val MEMORY_CAP = 200

/**
 * An id that leaves the snapshot (a 21st key pushes the oldest out of the default 20) may come
 * back at the same revision, so it is remembered; past [MEMORY_CAP] the lowest revisions go.
 */
private fun Map<String, Long>.capped(listed: Set<String>): Map<String, Long> =
    filterKeys { it in listed } +
        filterKeys { it !in listed }.entries.sortedByDescending { it.value }.take(MEMORY_CAP).map { it.toPair() }

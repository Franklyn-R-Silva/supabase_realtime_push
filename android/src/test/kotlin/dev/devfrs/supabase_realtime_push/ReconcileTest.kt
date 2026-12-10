package dev.devfrs.supabase_realtime_push

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue

internal class ReconcileTest {
    private fun n(
        id: String,
        revision: Long,
        silent: Boolean = false,
        title: String = "title $id",
        body: String? = null,
        data: String? = null,
        reply: Boolean = false,
    ) = SnapshotNotification(id, revision, title, body, silent, data, reply)

    private fun snapshot(vararg notifications: SnapshotNotification, badge: Int? = null) = Snapshot(badge, notifications.toList())

    private fun planFor(
        snapshot: Snapshot,
        shown: Set<String>,
        alerted: Map<String, Long> = emptyMap(),
        dismissed: Map<String, Long> = emptyMap(),
    ) = reconcile(snapshot, shown, Memory(alerted, dismissed))

    private fun Plan.alerts() = post.filter { it.alert }.map { it.notification.id }

    private fun Plan.posts() = post.map { it.notification.id }

    /** Applies [snapshot] after [before], with the shade holding everything [before] wanted shown. */
    private fun next(before: Plan, snapshot: Snapshot) = reconcile(snapshot, before.memory.posted.keys, before.memory)

    @Test
    fun cancelsWhatLeftTheSnapshot() {
        val plan = planFor(snapshot(n("a", 1)), shown = setOf("a", "b", "c"), alerted = mapOf("a" to 1))

        assertEquals(setOf("b", "c"), plan.cancel)
        assertEquals(listOf("a"), plan.posts())
    }

    @Test
    fun anEmptySnapshotClearsTheShade() {
        val plan = planFor(snapshot(), shown = setOf("a"), alerted = mapOf("a" to 1), dismissed = mapOf("a" to 1))

        assertEquals(setOf("a"), plan.cancel)
        assertTrue(plan.post.isEmpty())
        assertTrue(plan.memory.posted.isEmpty())
    }

    @Test
    fun alertsOnlyForANewIdOrAHigherRevision() {
        val plan = planFor(
            snapshot(n("new", 1), n("same", 5), n("grew", 7), n("older", 2)),
            shown = setOf("same", "grew", "older"),
            alerted = mapOf("same" to 5, "grew" to 6, "older" to 3),
        )

        assertEquals(listOf("new", "grew"), plan.alerts())
        assertTrue(plan.cancel.isEmpty())
    }

    @Test
    fun silentPostsWithoutAlertingAndStillRemembersTheRevision() {
        val plan = planFor(snapshot(n("a", 3, silent = true)), shown = emptySet())

        assertEquals(listOf("a"), plan.posts())
        assertTrue(plan.alerts().isEmpty())
        assertEquals(mapOf("a" to 3L), plan.memory.alerted)

        val unsilenced = next(plan, snapshot(n("a", 3)))
        assertEquals(listOf("a"), unsilenced.posts())
        assertTrue(unsilenced.alerts().isEmpty())
    }

    @Test
    fun aRepostAfterARebootDoesNotAlertAgain() {
        val before = planFor(snapshot(n("a", 4)), shown = emptySet())
        // The reboot emptied the shade; the memory survived on disk.
        val plan = reconcile(snapshot(n("a", 4)), emptySet(), before.memory)

        assertEquals(listOf("a"), plan.posts())
        assertTrue(plan.alerts().isEmpty())
    }

    @Test
    fun respectsTheDismissalUntilTheRevisionGrows() {
        val dismissed = mapOf("a" to 5L)

        val same = planFor(snapshot(n("a", 5)), shown = emptySet(), alerted = mapOf("a" to 5), dismissed = dismissed)
        assertTrue(same.post.isEmpty())
        assertEquals(dismissed, same.memory.dismissed)

        val grew = planFor(snapshot(n("a", 6)), shown = emptySet(), alerted = mapOf("a" to 5), dismissed = dismissed)
        assertEquals(listOf("a"), grew.alerts())
        assertTrue(grew.memory.dismissed.isEmpty())
    }

    @Test
    fun aDismissedNotificationStillShownIsCancelled() {
        val plan = planFor(snapshot(n("a", 5)), shown = setOf("a"), alerted = mapOf("a" to 5), dismissed = mapOf("a" to 5))

        assertEquals(setOf("a"), plan.cancel)
        assertTrue(plan.post.isEmpty())
        assertTrue(plan.memory.posted.isEmpty())
    }

    @Test
    fun remembersIdsThatLeftTheSnapshot() {
        val plan = planFor(
            snapshot(n("a", 2), n("b", 9)),
            shown = emptySet(),
            alerted = mapOf("a" to 1, "gone" to 4),
            dismissed = mapOf("b" to 9, "gone" to 4),
        )

        assertEquals(mapOf("a" to 2L, "b" to 9L, "gone" to 4L), plan.memory.alerted)
        assertEquals(mapOf("b" to 9L, "gone" to 4L), plan.memory.dismissed)
        assertEquals(setOf("a"), plan.memory.posted.keys)
    }

    @Test
    fun anIdBackAtTheSameRevisionDoesNotAlertAgain() {
        val first = planFor(snapshot(n("a", 5)), shown = emptySet())
        // A newer key pushed it out of the snapshot, then it came back.
        val back = next(next(first, snapshot()), snapshot(n("a", 5)))

        assertEquals(listOf("a"), back.posts())
        assertTrue(back.alerts().isEmpty())
    }

    @Test
    fun aDismissedIdBackAtTheSameRevisionStaysAway() {
        val first = planFor(snapshot(n("a", 5)), shown = emptySet(), alerted = mapOf("a" to 5), dismissed = mapOf("a" to 5))
        val back = next(next(first, snapshot()), snapshot(n("a", 5)))

        assertTrue(back.post.isEmpty())
    }

    @Test
    fun theCapForgetsTheLowestRevisionsThatLeftButNeverAListedId() {
        val gone = (1..MEMORY_CAP + 2).associate { "gone$it" to it.toLong() }
        val plan = planFor(snapshot(n("a", 0)), shown = emptySet(), alerted = gone, dismissed = gone + ("a" to 0L))

        val kept = gone - "gone1" - "gone2" + ("a" to 0L)
        assertEquals(kept, plan.memory.alerted)
        assertEquals(kept, plan.memory.dismissed)
    }

    @Test
    fun aRevisionThatWentBackKeepsTheHigherAlertedOne() {
        val plan = planFor(snapshot(n("a", 3)), shown = setOf("a"), alerted = mapOf("a" to 8))

        assertEquals(mapOf("a" to 8L), plan.memory.alerted)
        assertTrue(plan.alerts().isEmpty())
    }

    @Test
    fun anUnchangedSnapshotPostsNothing() {
        val first = planFor(snapshot(n("a", 1), n("b", 2, body = "x", data = """{"k":1}"""), badge = 3), shown = emptySet())
        assertEquals(listOf("a", "b"), first.posts())

        val again = next(first, snapshot(n("a", 1), n("b", 2, body = "x", data = """{"k":1}"""), badge = 3))
        assertTrue(again.post.isEmpty())
        assertTrue(again.cancel.isEmpty())
        assertEquals(first.memory, again.memory)
    }

    @Test
    fun onlyTheNotificationThatChangedIsReposted() {
        val first = planFor(snapshot(n("a", 1), n("b", 1), n("c", 1), n("d", 1), n("e", 1)), shown = emptySet())

        assertEquals(listOf("b"), next(first, snapshot(n("a", 1), n("b", 1, title = "new"), n("c", 1), n("d", 1), n("e", 1))).posts())
        assertEquals(listOf("c"), next(first, snapshot(n("a", 1), n("b", 1), n("c", 1, body = "now"), n("d", 1), n("e", 1))).posts())
        assertEquals(listOf("d"), next(first, snapshot(n("a", 1), n("b", 1), n("c", 1), n("d", 1, data = "{}"), n("e", 1))).posts())
        assertEquals(listOf("e"), next(first, snapshot(n("a", 1), n("b", 1), n("c", 1), n("d", 1), n("e", 1, silent = true))).posts())
        val replyOn = next(first, snapshot(n("a", 1, reply = true), n("b", 1), n("c", 1), n("d", 1), n("e", 1)))
        assertEquals(listOf("a"), replyOn.posts())
        assertTrue(replyOn.alerts().isEmpty())

        val grew = next(first, snapshot(n("a", 1), n("b", 2), n("c", 1), n("d", 1), n("e", 1)))
        assertEquals(listOf("b"), grew.posts())
        assertEquals(listOf("b"), grew.alerts())
    }

    @Test
    fun aChangeOfTitleAtTheSameRevisionIsAQuietUpdate() {
        val first = planFor(snapshot(n("a", 1)), shown = emptySet())
        val plan = next(first, snapshot(n("a", 1, title = "edited")))

        assertEquals(listOf("a"), plan.posts())
        assertTrue(plan.alerts().isEmpty())
    }

    @Test
    fun aNewChannelPictureTimeOrSenderAtTheSameRevisionIsAQuietUpdate() {
        val first = planFor(snapshot(n("a", 1)), shown = emptySet())

        val changes = listOf(
            n("a", 1).copy(channel = "offers"),
            n("a", 1).copy(largeIcon = "https://x/a.png"),
            n("a", 1).copy(image = "https://x/map.png"),
            n("a", 1).copy(time = 1),
            n("a", 1).copy(sender = "Ana"),
            n("a", 1).copy(conversationTitle = "Team"),
        )
        for (changed in changes) {
            val plan = next(first, snapshot(changed))
            assertEquals(listOf("a"), plan.posts())
            assertTrue(plan.alerts().isEmpty())
        }
    }

    @Test
    fun aNewLockScreenOrPublicTitleAtTheSameRevisionIsAQuietUpdate() {
        val first = planFor(snapshot(n("a", 1)), shown = emptySet())
        val redacted = next(first, snapshot(n("a", 1).copy(lockScreen = "redacted")))
        val titled = next(redacted, snapshot(n("a", 1).copy(lockScreen = "redacted", publicTitle = "New message")))

        for (plan in listOf(redacted, titled)) {
            assertEquals(listOf("a"), plan.posts())
            assertTrue(plan.alerts().isEmpty())
        }
    }

    @Test
    fun aNewGroupAtTheSameRevisionIsAQuietUpdate() {
        val first = planFor(snapshot(n("a", 1)), shown = emptySet())
        val grouped = next(first, snapshot(n("a", 1).copy(group = "chats")))

        assertEquals(listOf("a"), grouped.posts())
        assertTrue(grouped.alerts().isEmpty())
        assertTrue(next(grouped, snapshot(n("a", 1).copy(group = "chats"))).post.isEmpty())
    }

    @Test
    fun newActionsAtTheSameRevisionAreAQuietUpdate() {
        val first = planFor(snapshot(n("a", 1)), shown = emptySet())
        val approve = n("a", 1).copy(actions = listOf(SnapshotAction("approve", "Approve")))
        val added = next(first, snapshot(approve))

        assertEquals(listOf("a"), added.posts())
        assertTrue(added.alerts().isEmpty())
        assertTrue(next(added, snapshot(approve)).post.isEmpty())
        // A new label is a change too.
        assertEquals(listOf("a"), next(added, snapshot(n("a", 1).copy(actions = listOf(SnapshotAction("approve", "Aprovar"))))).posts())
    }

    @Test
    fun aNewProgressOrOngoingAtTheSameRevisionIsAQuietUpdateAndOnlyAHigherRevisionRings() {
        val placed = n("order", 1).copy(progress = Progress(1, 4), ongoing = true)
        val first = planFor(snapshot(placed), shown = emptySet())
        assertTrue(next(first, snapshot(placed)).post.isEmpty())

        val changes = listOf(
            placed.copy(progress = Progress(2, 4)),
            placed.copy(progress = Progress(0, 0, indeterminate = true)),
            placed.copy(progress = null),
            placed.copy(ongoing = false),
        )
        for (changed in changes) {
            val plan = next(first, snapshot(changed))
            assertEquals(listOf("order"), plan.posts())
            assertTrue(plan.alerts().isEmpty())
        }
        assertEquals(listOf("order"), next(first, snapshot(placed.copy(revision = 2, progress = Progress(3, 4)))).alerts())
    }

    @Test
    fun theBadgeRidesOnTheFirstAndMovesWithIt() {
        val first = planFor(snapshot(n("a", 1), n("b", 1), badge = 2), shown = emptySet())
        assertEquals(listOf(2, null), first.post.map { it.badge })

        assertEquals(listOf("a"), next(first, snapshot(n("a", 1), n("b", 1), badge = 5)).posts())

        val reordered = next(first, snapshot(n("b", 1), n("a", 1), badge = 2))
        assertEquals(listOf("b", "a"), reordered.posts())
        assertEquals(listOf(2, null), reordered.post.map { it.badge })
    }

    @Test
    fun postsOnlyWhatFitsInAndroids50WithTheConnectedOneMoreAndTheSummaries() {
        val fifty = (1..50).map { n("$it", 1) }
        // The "connected" notification, "+N more" and Android's own bundle of ungrouped ones keep 3.
        val ungrouped = planFor(Snapshot(null, fifty), shown = setOf("48"))
        assertEquals((1..47).map { "$it" }, ungrouped.posts())
        assertEquals(setOf("48"), ungrouped.cancel)

        // Each group brings its summary: 15 pairs and the first of the 16th.
        val paired = planFor(Snapshot(null, fifty.map { it.copy(group = "g${(it.id.toInt() + 1) / 2}") }), shown = emptySet())
        assertEquals(31, paired.post.size)

        // The user swiped "2": the summary of its group stays with "1", so "1" still counts it.
        val grouped = listOf(n("1", 1).copy(group = "g"), n("2", 1).copy(group = "g")) + fifty.drop(2)
        val alone = planFor(Snapshot(null, grouped), shown = emptySet(), dismissed = mapOf("2" to 1))
        assertEquals(listOf("1") + (3..47).map { "$it" }, alone.posts())

        // One that is not shown takes no room.
        val dismissed = planFor(Snapshot(null, fifty), shown = emptySet(), dismissed = mapOf("1" to 1))
        assertEquals((2..48).map { "$it" }, dismissed.posts())
    }

    @Test
    fun anIdMissingFromTheShadeIsPostedAgainEvenIfUnchanged() {
        val first = planFor(snapshot(n("a", 1), n("b", 1)), shown = emptySet())
        val plan = reconcile(snapshot(n("a", 1), n("b", 1)), setOf("a"), first.memory)

        assertEquals(listOf("b"), plan.posts())
        assertTrue(plan.alerts().isEmpty())
    }

    @Test
    fun theFocusedIdStaysOutOfTheShadeAndComesBackQuietly() {
        val listed = snapshot(n("chat", 3), n("other", 1))
        val focused = reconcile(listed, shown = setOf("chat"), memory = Memory(alerted = mapOf("chat" to 2)), focus = "chat")

        assertEquals(setOf("chat"), focused.cancel)
        assertEquals(listOf("other"), focused.posts())

        // The user left that screen without reading it: back, without ringing for what they saw.
        val after = next(focused, listed)
        assertEquals(listOf("chat"), after.posts())
        assertTrue(after.alerts().isEmpty())
    }

    @Test
    fun quietPostsNothingNewRingsForNothingAndUpdatesWhatIsShown() {
        val before = planFor(snapshot(n("shown", 1), n("gone", 1)), shown = emptySet())
        val listed = snapshot(n("shown", 2, title = "changed"), n("new", 1))
        val quiet = reconcile(listed, before.memory.posted.keys, before.memory, quiet = true)

        assertEquals(setOf("gone"), quiet.cancel)
        assertEquals(listOf("shown"), quiet.posts())
        assertTrue(quiet.alerts().isEmpty())

        // The app left the screen: the rest comes, without ringing for what the app already alerted.
        val after = next(quiet, listed)
        assertEquals(listOf("new"), after.posts())
        assertTrue(after.alerts().isEmpty())
    }

    @Test
    fun anEntryPastItsExpiryIsSkippedAndCancelledIfShown() {
        val listed = snapshot(n("expired", 1).copy(expiresAt = 1_000), n("later", 1).copy(expiresAt = 1_001), n("never", 1), badge = 2)
        val plan = reconcile(listed, shown = setOf("expired"), memory = Memory(), now = 1_000)

        assertEquals(setOf("expired"), plan.cancel)
        assertEquals(listOf("later", "never"), plan.posts())
        assertEquals(listOf(2, null), plan.post.map { it.badge })
    }

    @Test
    fun anExpiryIsAbsoluteSoTimePassingRepostsNothingAndAChangedOneIsAQuietUpdate() {
        val first = reconcile(snapshot(n("a", 1).copy(expiresAt = 5_000)), emptySet(), Memory(), now = 1_000)

        assertTrue(reconcile(snapshot(n("a", 1).copy(expiresAt = 5_000)), setOf("a"), first.memory, now = 2_000).post.isEmpty())
        val moved = reconcile(snapshot(n("a", 1).copy(expiresAt = 9_000)), setOf("a"), first.memory, now = 2_000)
        assertEquals(listOf("a"), moved.posts())
        assertTrue(moved.alerts().isEmpty())
    }
}

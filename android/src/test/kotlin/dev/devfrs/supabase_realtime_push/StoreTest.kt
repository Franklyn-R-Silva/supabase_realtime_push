package dev.devfrs.supabase_realtime_push

import android.app.NotificationManager
import android.content.Context
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import kotlin.test.assertEquals
import kotlin.test.assertNotEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue

@RunWith(RobolectricTestRunner::class)
internal class StoreTest {
    private val context: Context = RuntimeEnvironment.getApplication()
    private val store = Store(context)

    @Test
    fun keepsTheWholeConfigUntilCleared() {
        val config = Config(
            "https://x.supabase.co", "key", "snap", "Messages", "Connected", "Waiting", "ic_push", mapOf("offers" to "Offers"),
            channelImportance = mapOf("offers" to NotificationManager.IMPORTANCE_LOW), channelSound = mapOf("offers" to "offer"),
            channelVibration = mapOf("offers" to listOf(0L, 400L, 200L, 400L)), foregroundService = false,
            color = 0xFFFF6D00.toInt(), keepAliveWhileCharging = true, deliveryReceipts = true, privateChannel = true,
            silentOnScreen = true, replyTimeout = 7_000,
        )

        store.config = config
        assertEquals(config, Store(context).config)
        val unnamed = config.copy(channelName = null, connectedTitle = null, connectedText = null, color = null)
        store.config = unnamed
        assertEquals(unnamed, Store(context).config)
        store.config = null
        assertNull(store.config)
    }

    @Test
    fun aConfigSavedBeforeChannelImportanceReadsAllHigh() {
        val config = Config("https://x.supabase.co", "key", "snap", null, null, null, null, mapOf("offers" to "Offers"))
        store.config = config.copy(channelImportance = mapOf("offers" to NotificationManager.IMPORTANCE_LOW))
        // What an older version of the plugin saved.
        context.getSharedPreferences("dev.devfrs.supabase_realtime_push", Context.MODE_PRIVATE)
            .edit().remove("channelImportance").commit()

        assertEquals(config, Store(context).config)
    }

    @Test
    fun aKeySavedWithANewlineReadsTrimmed() {
        // What 0.1.0 saved for a key read from a file; the app starts it again only once unregistered or rejected.
        val config = Config("https://x.supabase.co", "key", "snap", null, null, null, null, emptyMap())
        store.config = config.copy(publishableKey = " key\n")

        assertEquals(config, Store(context).config)
    }

    @Test
    fun aRunningStatusWithoutTheDevicePairReadsUnregistered() {
        // What Auto Backup restores on a new phone: the prefs, never the pair.
        store.status = Store.RUNNING
        assertEquals(Store.UNREGISTERED, store.status)

        // A new pair nobody started: "stopped" would tell the app never to register it on its own.
        store.credentialsOrCreate()
        assertEquals(Store.UNREGISTERED, store.status)

        // Turned off with the pair kept is not the same as having no pair.
        store.status = Store.STOPPED
        assertEquals(Store.STOPPED, store.status)
    }

    @Test
    fun forgettingTheDeviceMakesTheNextPairNew() {
        val first = store.credentialsOrCreate()
        assertEquals(first, store.credentialsOrCreate())
        val key = store.tapKey()

        store.forgetDevice()
        assertNull(store.credentials())
        assertNotEquals(first, store.credentialsOrCreate())
        // And the key of its notifications' intents: one that outlived its notification no longer passes.
        assertNotEquals(key, store.tapKey())
    }

    @Test
    fun keepsTheLastErrorWithItsTimeUntilCleared() {
        val before = System.currentTimeMillis()
        store.saveError("snapshot failed: HTTP 401")

        val error = Store(context).lastError()
        assertEquals("snapshot failed: HTTP 401", error?.reason)
        assertTrue(error!!.at in before..System.currentTimeMillis())
        store.clearError()
        assertNull(store.lastError())
    }

    @Test
    fun keepsTheMemoryAndReadsACorruptOneAsEmpty() {
        val memory = Memory(alerted = mapOf("a" to 3L), dismissed = mapOf("b" to 2L), posted = mapOf("a" to "[3]"))
        store.saveMemory(memory)
        assertEquals(memory, Store(context).memory())

        context.getSharedPreferences("dev.devfrs.supabase_realtime_push", Context.MODE_PRIVATE)
            .edit().putString("alerted", "{not json").commit()
        assertEquals(memory.copy(alerted = emptyMap()), store.memory())
    }
}

package dev.devfrs.supabase_realtime_push

import android.app.AlarmManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ApplicationInfo
import android.content.pm.ServiceInfo
import android.net.ConnectivityManager
import android.net.Network
import android.net.TrafficStats
import android.os.BatteryManager
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.IBinder
import android.os.PowerManager
import android.os.Process
import android.os.SystemClock
import android.util.Log
import androidx.annotation.VisibleForTesting
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat
import okhttp3.OkHttpClient
import org.json.JSONObject
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong
import kotlin.concurrent.thread

/**
 * Holds the Realtime connection with the app closed and keeps the shade equal to the
 * snapshot (contract §5). No Flutter engine runs here.
 *
 * Foreground, with the "connected" notification, only while the app is not exempt from
 * battery optimization: an exempt app may run a background service, anything else is
 * stopped about a minute after the app leaves the screen. The choice is re-made on every
 * start command, the periodic watch included. With `foregroundService: false` it never goes
 * foreground: not exempt, it runs while the app is open and Android stops it soon after.
 *
 * The watch is an alarm broadcast to [WatchReceiver], which hands it to this service when
 * Android lets it start, and otherwise reads the snapshot itself ([readWithoutService]): the
 * system killed the service, or `foregroundService` is off and the app is closed.
 *
 * With the screen off it does not reconnect. The CPU sleeps, heartbeats stop, and the
 * server closes the idle socket within a minute; reconnecting then meant one TLS
 * handshake, join and snapshot per minute all night. The watch reads the snapshot instead,
 * and turning the screen on reconnects. Plugged in, with `keepAliveWhileCharging` and
 * `foregroundService`, a wake lock keeps the CPU awake instead, and the socket open as with the screen on.
 *
 * tool/loadtest/device.js copies its reconnect, watch and retry logic, screen on: change the two together.
 */
internal class RealtimePushService : Service(), PhoenixSocket.Listener {
    companion object {
        const val ACTION_WATCH = "dev.devfrs.supabase_realtime_push.WATCH"

        /** Started with startForegroundService: Android kills the app unless startForeground follows, exempt or not. */
        private const val EXTRA_FOREGROUND_REQUIRED = "dev.devfrs.supabase_realtime_push.FOREGROUND_REQUIRED"
        // Internal, like REFUSALS_BEFORE_WAIT and SNAPSHOT_RETRIES: PhoenixTest checks tool/loadtest/phoenix.js has the same.
        internal const val WATCH_INTERVAL_MS = 5 * 60_000L
        private const val WAKE_MS = 20_000L

        /** Refusals in a row (HTTP 429, a refused join) after which a reconnect waits [WATCH_INTERVAL_MS]. */
        internal const val REFUSALS_BEFORE_WAIT = 3

        /** Retries of a failed snapshot read, after about 2, 4 and 8 s, before leaving it to the next signal or watch. */
        internal const val SNAPSHOT_RETRIES = 3

        /** Throws when Android refuses (Android 12+ from the background, for instance). */
        fun start(context: Context) {
            val intent = Intent(context, RealtimePushService::class.java)
            if (isIgnoringBatteryOptimizations(context) || Store(context).config?.foregroundService == false) {
                context.startService(intent)
            } else {
                ContextCompat.startForegroundService(context, intent.putExtra(EXTRA_FOREGROUND_REQUIRED, true))
            }
        }

        fun stop(context: Context) {
            // The service may be gone already, its watch still set: the alarm outlives the process.
            cancelWatch(context)
            context.stopService(Intent(context, RealtimePushService::class.java))
        }

        /** Without SCHEDULE_EXACT_ALARM: Android may defer it, more so in Doze and for an app seldom opened. */
        fun scheduleWatch(context: Context) {
            val at = SystemClock.elapsedRealtime() + WATCH_INTERVAL_MS
            try {
                (context.getSystemService(Context.ALARM_SERVICE) as AlarmManager)
                    .setAndAllowWhileIdle(AlarmManager.ELAPSED_REALTIME_WAKEUP, at, watchIntent(context))
            } catch (e: Exception) {
                Log.w(TAG, "watch not scheduled: ${e.javaClass.simpleName}")
            }
        }

        fun cancelWatch(context: Context) {
            (context.getSystemService(Context.ALARM_SERVICE) as AlarmManager).cancel(watchIntent(context))
        }

        private fun watchIntent(context: Context): PendingIntent = PendingIntent.getBroadcast(
            context,
            0,
            Intent(context, WatchReceiver::class.java).setAction(ACTION_WATCH),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        /** For [readWithoutService], which has no service to own a client. */
        private val alone by lazy { OkHttpClient.Builder().connectTimeout(15, TimeUnit.SECONDS).callTimeout(10, TimeUnit.SECONDS).build() }

        /**
         * The watch without the service, on a background thread: schedules the next one first, so a
         * failure here never ends the watch, then reads and applies the snapshot under a wake lock.
         */
        fun readWithoutService(context: Context, http: OkHttpClient = alone) {
            val store = Store(context)
            if (store.status != Store.RUNNING) return
            val config = store.config ?: return
            val credentials = store.credentials() ?: return
            scheduleWatch(context)
            val wakeLock = (context.getSystemService(Context.POWER_SERVICE) as PowerManager)
                .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "supabase_realtime_push:watch")
            wakeLock.acquire(WAKE_MS)
            try {
                if (readSnapshot(context, http, config, credentials, Shade(context), store) is SnapshotResult.Rejected) cancelWatch(context)
            } finally {
                if (wakeLock.isHeld) wakeLock.release()
            }
        }

        /**
         * Without the battery exemption, Android 12+ lets neither the START_STICKY restart nor the
         * inexact watch alarm start a foreground service from the background: once the system kills
         * the process, the service stays down. The app on screen may start it, so every launch does.
         */
        fun restartIfRunning(context: Context) {
            if (Store(context).status != Store.RUNNING) return
            try {
                start(context)
            } catch (e: Exception) {
                Log.w(TAG, "service not restarted: ${e.javaClass.simpleName}")
            }
        }

        fun isIgnoringBatteryOptimizations(context: Context): Boolean =
            (context.getSystemService(Context.POWER_SERVICE) as PowerManager).isIgnoringBatteryOptimizations(context.packageName)
    }

    private lateinit var thread: HandlerThread
    private lateinit var handler: Handler
    private lateinit var socket: PhoenixSocket
    private lateinit var store: Store
    private lateinit var shade: Shade
    private lateinit var http: OkHttpClient
    private lateinit var wakeLock: PowerManager.WakeLock
    private lateinit var charging: PowerManager.WakeLock
    private val fetcher = Executors.newSingleThreadExecutor()
    private val funnel = FetchFunnel()

    /** elapsedRealtime of the oldest signal no read has started for, 0 when none: for [readSnapshot]'s timing line. */
    private val signalAt = AtomicLong()

    @Volatile private var config: Config? = null

    @Volatile private var credentials: Credentials? = null

    @Volatile private var stopped = false
    @VisibleForTesting
    internal var attempt = 0
    private var refusals = 0
    private var foreground = false
    private val reconnect = Runnable { connect() }

    /** Snapshot retries scheduled since the last signal, join, watch or read that worked. */
    @VisibleForTesting
    internal var retries = 0
    private val retry = Runnable { fetch() }

    // SCREEN_ON reaches only receivers registered in code, never the manifest.
    private val screenOn = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            handler.post {
                if (config == null || stopped) return@post
                // One still opening or joining may have died while the CPU slept, and its timeouts stop in sleep.
                if (socket.joined) socket.check() else reconnectNow()
            }
        }
    }

    // Like SCREEN_ON: since Android 8 the manifest gets neither.
    private val power = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            handler.post { if (followPower(intent.action == Intent.ACTION_POWER_CONNECTED) && !socket.active) reconnectNow() }
        }
    }

    // A new default network (Wi-Fi back, Wi-Fi to mobile data) would otherwise wait for the
    // backoff, up to 30 s, or for a heartbeat to time out on a socket left on the old path.
    private val network = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) {
            handler.post {
                if (config == null || stopped || !awake()) return@post
                if (socket.active) socket.check() else reconnectNow()
            }
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        thread = HandlerThread("supabase-realtime-push").also { it.start() }
        handler = Handler(thread.looper)
        store = Store(this)
        shade = Shade(this)
        wakeLock = (getSystemService(Context.POWER_SERVICE) as PowerManager)
            .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "supabase_realtime_push:fetch")
            .apply { setReferenceCounted(false) }
        charging = (getSystemService(Context.POWER_SERVICE) as PowerManager)
            .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "supabase_realtime_push:charging")
            .apply { setReferenceCounted(false) }
        // No read timeout and no OkHttp ping on the socket: the Phoenix heartbeat already
        // finds dead sockets, and a second clock out of phase would wake the radio twice as often.
        val socketClient = OkHttpClient.Builder().connectTimeout(15, TimeUnit.SECONDS).readTimeout(0, TimeUnit.MILLISECONDS).build()
        http = socketClient.newBuilder().callTimeout(10, TimeUnit.SECONDS).build()
        socket = PhoenixSocket(socketClient, handler, this)
        ContextCompat.registerReceiver(this, screenOn, IntentFilter(Intent.ACTION_SCREEN_ON), ContextCompat.RECEIVER_NOT_EXPORTED)
        val plug = IntentFilter(Intent.ACTION_POWER_CONNECTED).apply { addAction(Intent.ACTION_POWER_DISCONNECTED) }
        ContextCompat.registerReceiver(this, power, plug, ContextCompat.RECEIVER_NOT_EXPORTED)
        try {
            (getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager).registerDefaultNetworkCallback(network)
        } catch (e: Exception) {
            // SecurityException without ACCESS_NETWORK_STATE, or too many callbacks: the backoff still reconnects.
            Log.w(TAG, "network changes not followed: ${e.javaClass.simpleName}")
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val required = intent?.getBooleanExtra(EXTRA_FOREGROUND_REQUIRED, false) == true
        val current = store.config.takeIf { store.status == Store.RUNNING }
        val creds = store.credentials()
        if (current == null || creds == null) {
            if (required) enterForeground(current)
            stopSelf()
            return START_NOT_STICKY
        }
        // First thing: Android allows only a few seconds between startForegroundService and startForeground.
        if (!decideForeground(current, required)) {
            // Not exempt, and Android 12+ refused the foreground from the background (a sticky
            // restart, the watch). A background service would be stopped within a minute anyway.
            // The status stays running: the next app launch starts it again.
            val reason = "foreground not allowed from the background: waiting for the app to open"
            Log.w(TAG, reason)
            store.saveError(reason)
            // Until then the watch reads the snapshot without the service, kept started for the
            // read: a cached process is frozen on Android 14+, read half done.
            thread(name = "supabase-realtime-push-watch") {
                try {
                    readWithoutService(applicationContext)
                } finally {
                    // Does nothing once a later start came in (the app opened, say): that one keeps the service.
                    stopSelf(startId)
                }
            }
            return START_NOT_STICKY
        }
        stopped = false
        if (intent?.action == ACTION_WATCH) wakeLock.acquire(WAKE_MS)
        handler.post {
            val changed = current != config || creds != credentials
            config = current
            credentials = creds
            followPower(plugged())
            when {
                intent?.action == ACTION_WATCH -> watch()
                changed || !socket.active -> reconnectNow()
            }
        }
        scheduleWatch(this)
        return START_STICKY
    }

    override fun onDestroy() {
        stopped = true
        if (store.status != Store.RUNNING) cancelWatch(this)
        unregisterReceiver(screenOn)
        unregisterReceiver(power)
        try {
            (getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager).unregisterNetworkCallback(network)
        } catch (e: Exception) {
            // Never registered.
        }
        handler.post {
            socket.disconnect()
            // On the handler, after any followPower that read stopped before it changed.
            if (charging.isHeld) charging.release()
        }
        thread.quitSafely()
        // Not shutdownNow: interrupting a snapshot mid-post skipped saving what it posted, which then rang again.
        fetcher.shutdown()
        if (wakeLock.isHeld) wakeLock.release()
        super.onDestroy()
    }

    /** `false` when the service cannot keep running: it needs the foreground and Android refused it. */
    private fun decideForeground(config: Config, required: Boolean): Boolean {
        val wanted = config.foregroundService && !isIgnoringBatteryOptimizations(this)
        // Started with startForegroundService, it must call startForeground even to leave it at once.
        if ((wanted || required) && !foreground) enterForeground(config)
        if (!wanted && foreground) {
            ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
            foreground = false
        }
        return !wanted || foreground
    }

    private fun enterForeground(config: Config?) {
        shade.createChannels(config)
        val notification = shade.connectedNotification(config)
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                ServiceCompat.startForeground(this, Shade.CONNECTED_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_REMOTE_MESSAGING)
            } else {
                // The remoteMessaging type does not exist before Android 14; the manifest's type applies.
                startForeground(Shade.CONNECTED_ID, notification)
            }
            foreground = true
        } catch (e: Exception) {
            // ForegroundServiceStartNotAllowedException: Android 12+ outside its exemptions.
            Log.w(TAG, "foreground refused: ${e.javaClass.simpleName}")
        }
    }

    // Connection, on the handler thread.

    private fun connect() {
        val c = config ?: return
        val creds = credentials ?: return
        if (stopped) return
        // No request can carry the URL or key 0.1.0 saved unchecked (port 70000, a BOM before the key): the read
        // answers rejected and stops the service, where the socket would only fail and back off.
        if (runCatching { rpcRequest(c, c.snapshotFunction, JSONObject()) }.isFailure) return requestSnapshot()
        socket.connect(Phoenix.websocketUrl(c.supabaseUrl, c.publishableKey), Phoenix.channelTopic(creds.topic), c.publishableKey, c.privateChannel)
    }

    private fun reconnectNow() {
        attempt = 0
        handler.removeCallbacks(reconnect)
        connect()
    }

    override fun onJoined() {
        refusals = 0
        // No backoff reset here: a server that accepts the join and drops it a second later would get a reconnect a second.
        requestSnapshot()
    }

    override fun onChanged() {
        signalAt.compareAndSet(0, SystemClock.elapsedRealtime())
        requestSnapshot()
    }

    override fun onDropped(reason: String, joinedForMs: Long, refused: Boolean) {
        if (stopped) return
        refusals = if (refused) refusals + 1 else 0
        // Never joined: why nothing arrives (HTTP 429, join refused). A drop after a join is ordinary.
        if (joinedForMs == 0L) store.saveError(reason)
        if (!awake()) {
            Log.d(TAG, "screen off: reconnecting when it turns on, the watch reads the snapshot meanwhile")
            return
        }
        // A full server, or public channels turned off, will not change in seconds; the watch reads the snapshot meanwhile.
        val delay = if (refusals >= REFUSALS_BEFORE_WAIT) WATCH_INTERVAL_MS else Phoenix.reconnectDelayMs(attempt, joinedForMs)
        attempt = Phoenix.nextAttempt(attempt, joinedForMs)
        Log.d(TAG, "reconnecting in $delay ms")
        handler.removeCallbacks(reconnect)
        handler.postDelayed(reconnect, delay)
    }

    /** The screen is on, or [charging] keeps the CPU, and so the heartbeat, awake. */
    private fun awake(): Boolean = charging.isHeld || (getSystemService(Context.POWER_SERVICE) as PowerManager).isInteractive

    /** The screen is off, or the long wait after refusals: only the watch reads the snapshot. */
    private fun watchReads(): Boolean = !awake() || refusals >= REFUSALS_BEFORE_WAIT

    // Plugged in, as POWER_CONNECTED means it. BatteryManager.isCharging also wants the level going up, which a charge limit stops.
    private fun plugged(): Boolean =
        (registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))?.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0) ?: 0) != 0

    /**
     * Holds [charging] while plugged in with `keepAliveWhileCharging`, only with `foregroundService`: without it
     * Android 14+ can freeze the process (#125). `true` when it just took it.
     */
    private fun followPower(plugged: Boolean): Boolean {
        val keep = plugged && !stopped && config?.let { it.keepAliveWhileCharging && it.foregroundService } == true
        if (keep == charging.isHeld) return false
        // No timeout: released on unplug, on stop, and by Android with the process.
        if (keep) charging.acquire() else charging.release()
        return keep
    }

    // The watch: a wake-up every few minutes, even in Doze, without SCHEDULE_EXACT_ALARM.

    private fun watch() {
        when {
            watchReads() -> requestSnapshot()
            !socket.active -> reconnectNow()
            else -> {
                socket.check()
                // Realtime can drop a broadcast and keep the socket (the events-per-second limit): read anyway.
                requestSnapshot()
            }
        }
    }

    // Snapshot: signals and joins go through the funnel, one fetch running and one waiting.

    /** A join, a signal or the watch: reads now, so a pending retry is moot. */
    private fun requestSnapshot() {
        cancelRetry()
        fetch()
    }

    private fun cancelRetry() {
        handler.removeCallbacks(retry)
        retries = 0
    }

    private fun fetch() {
        if (!funnel.request()) return
        try {
            fetcher.execute {
                wakeLock.acquire(WAKE_MS)
                var result: SnapshotResult? = null
                try {
                    do {
                        // An escaped exception would crash the app and leave the funnel shut for good.
                        result = try {
                            fetchOnce()
                        } catch (e: Exception) {
                            Log.w(TAG, "snapshot not applied: ${e.javaClass.simpleName}")
                            null
                        }
                    } while (funnel.done())
                } finally {
                    if (wakeLock.isHeld) wakeLock.release()
                }
                result?.let { handler.post { onRead(it) } }
            }
        } catch (e: Exception) {
            // The executor is shut down: the service is going away.
        }
    }

    private fun fetchOnce(): SnapshotResult? {
        // Taken first: a signal that comes during this read waits for the next one.
        val signal = signalAt.getAndSet(0)
        val c = config ?: return null
        val creds = credentials ?: return null
        if (stopped) return null
        val result = readSnapshot(this, http, c, creds, shade, store, signal)
        if (result is SnapshotResult.Rejected) {
            stopped = true
            stopSelf()
        }
        return result
    }

    /** The last read of a fetch, on the handler: one that failed may be retried, without the wake lock meanwhile. */
    @VisibleForTesting
    internal fun onRead(result: SnapshotResult) {
        if (result !is SnapshotResult.Failed) return cancelRetry()
        // A read already running (a signal came meanwhile) decides instead.
        if (!result.retry || retries >= SNAPSHOT_RETRIES || funnel.busy || watchReads()) return
        val delay = Phoenix.snapshotRetryDelayMs(retries++)
        Log.d(TAG, "retrying the snapshot in $delay ms")
        handler.removeCallbacks(retry)
        handler.postDelayed(retry, delay)
    }
}

/**
 * Reads the snapshot and makes the shade match it, then sends receipts for what it posted new and
 * reports the phone's settings if they changed. [SnapshotResult.Rejected] when the server does not know the pair: the status is then
 * `rejected` and the shade empty. `null` when the pair changed meanwhile. Blocking: off the main thread.
 * [signalAt], the elapsedRealtime of the signal this read answers (0 for a join or the watch), adds a timing line.
 * In a debuggable app, a `bytes snapshot` line last: what the read moved, and the app's traffic over that second and so far.
 */
internal fun readSnapshot(context: Context, http: OkHttpClient, config: Config, credentials: Credentials, shade: Shade, store: Store, signalAt: Long = 0): SnapshotResult? {
    val bytes = if (context.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE != 0) ReadBytes() else null
    val uid = Process.myUid()
    val sampledAt = SystemClock.elapsedRealtime()
    val rx = if (bytes == null) 0L else TrafficStats.getUidRxBytes(uid)
    val tx = if (bytes == null) 0L else TrafficStats.getUidTxBytes(uid)
    val read = Shade.reads.incrementAndGet()
    val result = fetchSnapshot(http, config, credentials, bytes)
    val answeredAt = SystemClock.elapsedRealtime()
    // Signed out, maybe in as someone else, while this was in flight: the answer is about a pair that is gone.
    if (store.credentials() != credentials) return null
    when (result) {
        is SnapshotResult.Ok -> run {
            val iconSize = context.resources.getDimensionPixelSize(android.R.dimen.notification_large_icon_width)
            LargeIcons.prefetch(http, result.snapshot.notifications, iconSize, shade.shownImages(), shade.shownIcons())
            // The shade and Dart in one step: another read's snapshot comes whole before or after this one.
            val (delivered, applied) = synchronized(Shade.LOCK) {
                // A read that began later was applied already: this answer may be older.
                if (read < Shade.lastRead) return@run
                Shade.lastRead = read
                // A sign-out and another user's start during the download: the shade and Dart get nothing of this pair's.
                val (delivered, silenced) = shade.apply(result.snapshot, config, credentials)
                delivered to LastSnapshot.applied(result.snapshot, store, credentials, silenced)
            }
            // Legs 2 and 3 of a delivery's time (tool/measure/README.md), pictures' download included.
            if (signalAt != 0L) {
                Log.d(TAG, "timing signal→response=${answeredAt - signalAt}ms response→posted=${SystemClock.elapsedRealtime() - answeredAt}ms")
            }
            // After the shade, and only for a pair the server just accepted and still the one stored: a late report
            // would set `reported` for the next user's device, which then skips its own.
            if (store.status == Store.RUNNING && store.credentials() == credentials) {
                store.clearError()
                sendReceipts(http, config, credentials, delivered)
                reportIfChanged(context, http, config, credentials, store)
            }
            // Last: it may wait for the app's handler. Not for a pair a stop() or sign-out ended during the receipts and
            // report, nor once a newer read was applied meanwhile: the handler would end on the older snapshot.
            val newest = synchronized(Shade.LOCK) { read == Shade.lastRead }
            if (applied != null && newest && store.status == Store.RUNNING && store.credentials() == credentials) BackgroundSnapshot.run(context, applied)
        }
        is SnapshotResult.Rejected -> {
            // A stop() while this was in flight wins, and has cleared everything: rejected, the app would start it again.
            if (store.changeStatus(Store.RUNNING, Store.REJECTED)) {
                Log.w(TAG, "the server does not know this device: stopping")
                shade.clear()
                LastSnapshot.clear()
                // As stop() does: the ids and revisions of a user the server no longer knows.
                store.clearMemory()
            }
        }
        is SnapshotResult.Failed -> {
            val reason = "snapshot failed: ${result.reason}"
            Log.w(TAG, reason)
            store.saveError(reason)
            http.dropIdleConnections()
        }
    }
    // Not for a rejected pair: the app may start a new one within that second, and the caller would then stop it.
    if (bytes != null && result !is SnapshotResult.Rejected) {
        // TrafficStats caches a uid's counts (950 ms on Android 17): count again a second after, the legs already logged.
        SystemClock.sleep(maxOf(0L, sampledAt + 1_000 - SystemClock.elapsedRealtime()))
        val rxNow = TrafficStats.getUidRxBytes(uid)
        val txNow = TrafficStats.getUidTxBytes(uid)
        val entries = (result as? SnapshotResult.Ok)?.snapshot?.notifications?.size ?: "-"
        Log.d(TAG, "bytes snapshot entries=$entries $bytes uid rx=+${rxNow - rx} tx=+${txNow - tx} total rx=$rxNow tx=$txNow")
    }
    return result
}

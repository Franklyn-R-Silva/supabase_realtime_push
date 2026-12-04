package dev.devfrs.supabase_realtime_push

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.util.Log
import androidx.annotation.VisibleForTesting
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.FlutterCallbackInformation
import java.util.Collections
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/**
 * Runs the app's `onBackgroundSnapshot` handler (contract §6) for each snapshot applied while no activity of the
 * app is attached: with one, the app's engine runs and gets it on `snapshots`. The headless engine starts with the
 * first such snapshot once a handler is registered, never before, and is kept as long as the process.
 */
internal object BackgroundSnapshot {
    const val CHANNEL = "supabase_realtime_push/background"

    /** How long one run may keep the CPU awake, and the next snapshot read waiting. */
    private const val LIMIT_MS = 20_000L

    /** The plugins attached to an activity: their engine gets each snapshot on `snapshots`. */
    val activities: MutableSet<Any> = Collections.synchronizedSet(HashSet())

    /** Hands a snapshot to the engine and calls the last argument once the handler returned. Tests replace it. */
    @VisibleForTesting
    internal var send: (Context, Long, Long, Map<String, Any?>, () -> Unit) -> Unit = { context, dispatcher, handler, snapshot, done ->
        Handler(Looper.getMainLooper()).post { toEngine(context, dispatcher, handler, snapshot, done) }
    }

    // The engine's end of the channel, on the main thread.
    private var channel: MethodChannel? = null

    /**
     * Hands [snapshot] to the handler, when one is registered and no activity is attached, and waits until it
     * returns or [limitMs] pass: a handler that hangs must not hold up the shade. The caller keeps the process
     * alive meanwhile. Blocking: off the main thread.
     */
    fun run(context: Context, snapshot: Map<String, Any?>, limitMs: Long = LIMIT_MS) {
        if (activities.isNotEmpty()) return
        val (dispatcher, handler) = Store(context).backgroundHandles() ?: return
        val wakeLock = (context.getSystemService(Context.POWER_SERVICE) as PowerManager)
            .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "supabase_realtime_push:background")
        wakeLock.acquire(limitMs)
        try {
            val done = CountDownLatch(1)
            send(context.applicationContext, dispatcher, handler, snapshot, done::countDown)
            if (!done.await(limitMs, TimeUnit.MILLISECONDS)) Log.w(TAG, "background snapshot handler still running after $limitMs ms: not waiting")
        } finally {
            if (wakeLock.isHeld) wakeLock.release()
        }
    }

    private fun toEngine(context: Context, dispatcher: Long, handler: Long, snapshot: Map<String, Any?>, done: () -> Unit) {
        try {
            val channel = channel ?: start(context, dispatcher)?.also { channel = it } ?: return done()
            channel.invokeMethod(
                "snapshot",
                mapOf("handler" to handler, "snapshot" to snapshot),
                object : MethodChannel.Result {
                    override fun success(result: Any?) = done()

                    override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                        // Without the message: it may carry what the notifications say.
                        Log.w(TAG, "the background snapshot handler threw")
                        done()
                    }

                    override fun notImplemented() = done()
                },
            )
        } catch (e: Exception) {
            Log.w(TAG, "background snapshot handler not run: ${e.javaClass.simpleName}")
            done()
        }
    }

    /** A headless engine running the package's dispatcher, or null when Flutter no longer knows its handle. */
    private fun start(context: Context, dispatcher: Long): MethodChannel? {
        // The lookup needs Flutter loaded; looked up before the engine so a missing handle never builds one per read.
        FlutterInjector.instance().flutterLoader().run {
            startInitialization(context)
            ensureInitializationComplete(context, null)
        }
        val callback = FlutterCallbackInformation.lookupCallbackInformation(dispatcher)
        if (callback == null) {
            // Not in Flutter's callback cache (a restored backup, say): the app's next onBackgroundSnapshot puts it back.
            Log.w(TAG, "background snapshot dispatcher not found")
            return null
        }
        // The first engine in the process starts the Dart VM. The app's plugins attach to it too.
        val engine = FlutterEngine(context)
        engine.dartExecutor.executeDartCallback(
            DartExecutor.DartCallback(context.assets, FlutterInjector.instance().flutterLoader().findAppBundlePath(), callback),
        )
        // Dart holds a message that arrives before the dispatcher sets its handler.
        return MethodChannel(engine.dartExecutor, CHANNEL)
    }
}

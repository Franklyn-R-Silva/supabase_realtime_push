package dev.devfrs.supabase_realtime_push

import android.app.Activity
import android.app.Application
import android.content.Intent
import android.os.Bundle
import java.util.Collections
import java.util.WeakHashMap

/**
 * The snapshot id the app shows on screen right now (`setFocus`), held in memory: the service
 * runs in the app process. It counts only while an activity of the app is started, so a focus
 * left set when the user goes home never hides a notification.
 */
internal object Focus {
    @Volatile var id: String? = null

    // Lifecycle callbacks run on the main thread; the service only reads it.
    @Volatile private var started = 0

    /**
     * The activities [started] counts. One already started when [follow] ran, such as a native splash that opens
     * the Flutter activity, was never counted, so its stop must not uncount the activity on screen.
     */
    private val counted = Collections.newSetFromMap(WeakHashMap<Activity, Boolean>())
    private var followed: Application? = null

    val onScreen: Boolean get() = started > 0

    /** The id to keep out of the shade, or `null`. */
    fun current(): String? = id.takeIf { onScreen }

    /** Starts counting the app's started activities. The plugin calls it from every engine. */
    @Synchronized
    fun follow(application: Application) {
        if (followed === application) return
        followed = application
        started = 0
        counted.clear()
        application.registerActivityLifecycleCallbacks(object : Application.ActivityLifecycleCallbacks {
            override fun onActivityStarted(activity: Activity) {
                if (!counted.add(activity)) return
                started++
                // Android stopped the service about a minute after the app left the screen, and coming back is no new
                // launch: without this, nothing arrives until the watch.
                if (started == 1 && Store(application).config?.foregroundService == false) RealtimePushService.restartIfRunning(application)
            }

            override fun onActivityStopped(activity: Activity) {
                if (!counted.remove(activity)) return
                started--
                // `onScreen: silent` kept what arrived out of the shade: read now, not at the next signal or watch (5 min).
                // The watch's own way in, which starts the service or reads without it. A rotation comes right back.
                if (started == 0 && !activity.isChangingConfigurations && Store(application).config?.silentOnScreen == true) {
                    application.sendBroadcast(Intent(application, WatchReceiver::class.java).setAction(RealtimePushService.ACTION_WATCH))
                }
            }

            override fun onActivityCreated(activity: Activity, savedInstanceState: Bundle?) = Unit
            override fun onActivityResumed(activity: Activity) = Unit
            override fun onActivityPaused(activity: Activity) = Unit
            override fun onActivitySaveInstanceState(activity: Activity, outState: Bundle) = Unit
            override fun onActivityDestroyed(activity: Activity) = Unit
        })
    }
}

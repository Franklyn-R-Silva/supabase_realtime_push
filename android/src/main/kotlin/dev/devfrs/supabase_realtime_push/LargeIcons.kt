package dev.devfrs.supabase_realtime_push

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.os.SystemClock
import android.util.Log
import android.util.LruCache
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import java.net.Inet6Address
import java.net.InetAddress
import java.util.concurrent.TimeUnit

/**
 * The pictures beside notification text (`largeIcon`), downloaded before the shade takes its
 * lock: a download under it would hold up a swipe on the main thread.
 */
internal object LargeIcons {
    /** Bigger downloads are skipped: an avatar is a few kilobytes. */
    private const val MAX_DOWNLOAD = 1L shl 20

    /** For all of a snapshot's icons together: a down image host delays the shade by this much, not per icon. */
    private const val BUDGET_MS = 5_000L

    /**
     * A URL that failed waits this long before it is tried again, instead of costing a download (or the
     * whole budget, for a host that never answers) on every snapshot.
     * shortcut: one that only ran out of the shared budget waits too; judge each by its own time if that bites.
     */
    private const val RETRY_MS = 10 * 60_000L
    private val failed = LruCache<String, Long>(64)

    /**
     * By bitmap bytes: about 24 icons at the xxxhdpi size (256 px, 256 KB each), so a full default
     * snapshot (20) fits. Smaller than a snapshot's icons, the LRU evicted each one just before its
     * turn: every snapshot downloaded them all again, and an icon evicted before its post went without it.
     * shortcut: a snapshot with more than ~24 distinct icons thrashes again; cache compressed bytes if apps list more.
     */
    private val cache = object : LruCache<String, Bitmap>(6 shl 20) {
        override fun sizeOf(key: String, value: Bitmap) = value.byteCount
    }

    fun get(url: String?): Bitmap? = url?.let { cache.get(it) }

    /** Blocking, off the main thread: fetches what [notifications] need and the cache lacks. */
    fun prefetch(client: OkHttpClient, notifications: List<SnapshotNotification>, sizePx: Int) {
        val deadline = SystemClock.elapsedRealtime() + BUDGET_MS
        for (url in notifications.mapNotNull { it.largeIcon }.distinct()) {
            if (cache.get(url) != null) continue
            if (failed.get(url)?.let { SystemClock.elapsedRealtime() - it < RETRY_MS } == true) continue
            val left = deadline - SystemClock.elapsedRealtime()
            if (left <= 0) break
            val icon = download(client, url, left)?.let { decodeIcon(it, sizePx) }
            if (icon != null) cache.put(url, icon) else failed.put(url, SystemClock.elapsedRealtime())
        }
    }

    private fun download(client: OkHttpClient, url: String, timeoutMs: Long): ByteArray? = try {
        val call = client.newCall(Request.Builder().url(url).build()).apply { timeout().timeout(timeoutMs, TimeUnit.MILLISECONDS) }
        call.execute().use { response ->
            val source = response.body?.source()
            when {
                !response.isSuccessful || source == null -> null.also { Log.w(TAG, "large icon failed: HTTP ${response.code}") }
                // request() is true only when more than the limit is there.
                source.request(MAX_DOWNLOAD + 1) -> null.also { Log.w(TAG, "large icon skipped: over 1 MB") }
                else -> source.buffer.readByteArray()
            }
        }
    } catch (e: Exception) {
        // Never the URL: it can name the sender.
        Log.w(TAG, "large icon failed: ${e.javaClass.simpleName}")
        null
    }
}

/**
 * Decodes [bytes] to fit a [sizePx] square. Sampled while decoding, so a small file that claims
 * a huge picture never fills the memory, and scaled down after, so the notification stays far
 * below the binder's transaction limit.
 */
internal fun decodeIcon(bytes: ByteArray, sizePx: Int): Bitmap? {
    val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
    val longest = maxOf(bounds.outWidth, bounds.outHeight)
    if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return null
    var sample = 1
    while (longest / (sample * 2) >= sizePx) sample *= 2
    val bitmap = BitmapFactory.decodeByteArray(bytes, 0, bytes.size, BitmapFactory.Options().apply { inSampleSize = sample })
        ?: return null
    val scale = sizePx.toFloat() / maxOf(bitmap.width, bitmap.height)
    if (scale >= 1f) return bitmap
    val width = (bitmap.width * scale).toInt().coerceAtLeast(1)
    val height = (bitmap.height * scale).toInt().coerceAtLeast(1)
    return Bitmap.createScaledBitmap(bitmap, width, height, true)
}

/**
 * Whether [url]'s host is an IP literal in a private, loopback or link-local range: the phone would
 * send a request inside the network it is on.
 * shortcut: literals only, never a DNS lookup, so a name that resolves to such an address passes; check the resolved address in a custom Dns if that matters.
 */
internal fun isPrivateIpHost(url: String): Boolean {
    // OkHttp's own parse: the host it would connect to, an IPv4-mapped IPv6 one already as IPv4.
    val host = url.toHttpUrlOrNull()?.host ?: return false
    val parts = host.split('.')
    // Android reads only a plain a.b.c.d (no leading zeros) as an IPv4 literal; anything else is a name.
    val ipv4 = parts.size == 4 && parts.all { part -> part.toIntOrNull()?.let { it in 0..255 && it.toString() == part } == true }
    val address = when {
        ipv4 -> InetAddress.getByAddress(parts.map { it.toInt().toByte() }.toByteArray())
        ':' in host -> InetAddress.getByName(host)
        else -> return false
    }
    return address.isLoopbackAddress || address.isSiteLocalAddress || address.isLinkLocalAddress || address.isAnyLocalAddress ||
        // fc00::/7, IPv6's private range, which InetAddress has no check for.
        (address is Inet6Address && (address.address[0].toInt() and 0xfe) == 0xfc)
}

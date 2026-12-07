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
 * The pictures beside notification text (`largeIcon`) and under it (`image`), downloaded before
 * the shade takes its lock: a download under it would hold up a swipe on the main thread.
 */
internal object LargeIcons {
    /** Bigger downloads are skipped: an avatar is a few kilobytes, a photo a few hundred. */
    private const val MAX_DOWNLOAD = 1L shl 20

    /** For all of a snapshot's pictures together: a down image host delays the shade by this much, not per picture. */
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

    /**
     * The longest side of an `image`, about a phone's width: at most 4 MB decoded (a square; 2 MB for a
     * 2:1 picture), and under 16 MB while decoding, whatever size the file claims. A bitmap reaches the
     * system in shared memory, not the binder's 1 MB buffer, and Android 9+ scales a big picture down
     * to its own maximum anyway.
     */
    private const val IMAGE_PX = 1024

    /**
     * By bitmap bytes: four 1024 x 512 pictures. Only from a download to its first post: once shown, a
     * picture stays in its notification, and a repost takes it from there ([Shade]).
     * shortcut: a snapshot that brings more new pictures than fit posts the first ones without, and the next snapshot downloads them again.
     */
    private val images = object : LruCache<String, Bitmap>(8 shl 20) {
        override fun sizeOf(key: String, value: Bitmap) = value.byteCount
    }

    fun get(url: String?): Bitmap? = url?.let { cache.get(it) }

    fun image(url: String?): Bitmap? = url?.let { images.get(it) }

    /**
     * Blocking, off the main thread: fetches what [notifications] need and the caches lack, icons
     * first. [shown] is the image each shown notification already has the picture of, by id ([Shade.shownImages]);
     * [shownIcons], likewise its large icon ([Shade.shownIcons]).
     */
    fun prefetch(
        client: OkHttpClient,
        notifications: List<SnapshotNotification>,
        sizePx: Int,
        shown: Map<String, String> = emptyMap(),
        shownIcons: Map<String, String> = emptyMap(),
    ) {
        // No redirect: only the snapshot's URL passed the https and private address checks, not where it leads.
        val direct = client.newBuilder().followRedirects(false).build()
        val deadline = SystemClock.elapsedRealtime() + BUDGET_MS
        fun fetch(urls: List<String>, into: LruCache<String, Bitmap>, px: Int) {
            for (url in urls.distinct()) {
                if (into.get(url) != null) continue
                if (failed.get(url)?.let { SystemClock.elapsedRealtime() - it < RETRY_MS } == true) continue
                val left = deadline - SystemClock.elapsedRealtime()
                if (left <= 0) return
                val picture = download(direct, url, left)?.let { decodeIcon(it, px) }
                if (picture != null) into.put(url, picture) else failed.put(url, SystemClock.elapsedRealtime())
            }
        }
        fetch(notifications.mapNotNull { n -> n.largeIcon?.takeIf { shownIcons[n.id] != it } }, cache, sizePx)
        fetch(notifications.mapNotNull { n -> n.image?.takeIf { shown[n.id] != it } }, images, IMAGE_PX)
    }

    private fun download(client: OkHttpClient, url: String, timeoutMs: Long): ByteArray? = try {
        val call = client.newCall(Request.Builder().url(url).build()).apply { timeout().timeout(timeoutMs, TimeUnit.MILLISECONDS) }
        call.execute().use { response ->
            val source = response.body?.source()
            when {
                !response.isSuccessful || source == null -> null.also { Log.w(TAG, "picture failed: HTTP ${response.code}") }
                // request() is true only when more than the limit is there.
                source.request(MAX_DOWNLOAD + 1) -> null.also { Log.w(TAG, "picture skipped: over 1 MB") }
                else -> source.buffer.readByteArray()
            }
        }
    } catch (e: Exception) {
        // Never the URL: it can name the sender.
        Log.w(TAG, "picture failed: ${e.javaClass.simpleName}")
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

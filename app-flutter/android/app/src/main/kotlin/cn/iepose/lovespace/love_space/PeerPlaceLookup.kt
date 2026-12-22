package cn.iepose.lovespace.love_space

import android.content.Context
import android.location.Address
import android.location.Geocoder
import android.os.Build
import java.util.Locale
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

internal class PeerPlaceLookup(private val log: (String) -> Unit) {
    // System Geocoder cache (Android OS Geocoder only; WGS84 inputs, throttled)
    private val geocodeExecutor = Executors.newSingleThreadExecutor()
    @Volatile var cachedPlaceName = ""
        private set
    @Volatile private var lastGeocodeLat: Double? = null
    @Volatile private var lastGeocodeLng: Double? = null
    @Volatile private var lastGeocodeAtMs = 0L
    @Volatile private var geocodeInFlight = false

    /** Android OS Geocoder reverse lookup on single background thread (no third-party APIs). */
    fun maybeGeocodeAsync(ctx: Context, wgsLat: Double, wgsLng: Double) {
        val now = System.currentTimeMillis()
        if (geocodeInFlight) return
        if (!PlaceFormatter.shouldRegeocode(
                lastGeocodeLat, lastGeocodeLng, lastGeocodeAtMs, wgsLat, wgsLng, now)) {
            return
        }
        if (!Geocoder.isPresent()) return
        geocodeInFlight = true
        val appCtx = ctx.applicationContext ?: ctx
        geocodeExecutor.execute {
            try {
                val geocoder = Geocoder(appCtx, Locale.CHINA)
                var first: Address? = null
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    val latch = CountDownLatch(1)
                    geocoder.getFromLocation(wgsLat, wgsLng, 1) { list ->
                        first = list.firstOrNull()
                        latch.countDown()
                    }
                    latch.await(3, TimeUnit.SECONDS)
                } else {
                    @Suppress("DEPRECATION")
                    first = geocoder.getFromLocation(wgsLat, wgsLng, 1)?.firstOrNull()
                }
                val addr = first
                val formatted = if (addr != null) {
                    PlaceFormatter.formatAddress(
                        adminArea = addr.adminArea,
                        locality = addr.locality,
                        subLocality = addr.subLocality,
                        thoroughfare = addr.thoroughfare,
                        featureName = addr.featureName,
                        addressLine = if (addr.maxAddressLineIndex >= 0) addr.getAddressLine(0) else null,
                    )
                } else {
                    ""
                }
                if (formatted.isNotEmpty()) {
                    cachedPlaceName = formatted
                }
                lastGeocodeLat = wgsLat
                lastGeocodeLng = wgsLng
                lastGeocodeAtMs = System.currentTimeMillis()
            } catch (e: Exception) {
                log("geocode failed (ignored): ${e.message}")
                lastGeocodeLat = wgsLat
                lastGeocodeLng = wgsLng
                lastGeocodeAtMs = System.currentTimeMillis()
            } finally {
                geocodeInFlight = false
            }
        }
    }
}

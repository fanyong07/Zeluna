package app.anime.anime

import android.app.Activity
import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.TrafficStats
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.Process
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

class NetworkStatusMethodChannel(context: Context, messenger: BinaryMessenger) {
    private val manager = context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
    private val channel = MethodChannel(messenger, "app.anime.anime/network-status")

    private val changes = EventChannel(messenger, "app.anime.anime/download-network-changes")
    private val main = Handler(Looper.getMainLooper())
    private var observer: ConnectivityManager.NetworkCallback? = null

    init {
        changes.setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
                stopObserving()
                if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) return
                val listener = object : ConnectivityManager.NetworkCallback() {
                    private fun changed() {
                        main.post { if (observer === this) events.success(null) }
                    }

                    override fun onAvailable(network: Network) = changed()
                    override fun onLost(network: Network) = changed()
                    override fun onCapabilitiesChanged(
                        network: Network, caps: NetworkCapabilities,
                    ) = changed()
                }
                observer = listener
                try {
                    manager.registerDefaultNetworkCallback(listener)
                } catch (_: RuntimeException) {
                    observer = null
                    // Dart also checks at request boundaries and while reading large files.
                    events.error("network_unavailable", null, null)
                }
            }

            override fun onCancel(arguments: Any?) = stopObserving()
        })

        // A launcher tap must never start a metered live test. Only the
        // isolated QA package, explicitly started for this run, may opt in.
        val liveQa = context.packageName == "app.anime.anime.qa" &&
            (context as? Activity)?.intent?.getBooleanExtra("zelunaLiveQa", false) == true
        channel.setMethodCallHandler { call, result ->
            when {
                call.method == "isUnmetered" -> result.success(isUnmetered())
                call.method == "downloadNetwork" -> result.success(downloadNetwork())
                liveQa && call.method == "qaTrafficBytes" -> {
                    val uid = Process.myUid()
                    val rx = TrafficStats.getUidRxBytes(uid)
                    val tx = TrafficStats.getUidTxBytes(uid)
                    result.success(if (rx >= 0 && tx >= 0) rx + tx else null)
                }
                else -> result.notImplemented()
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun isUnmetered(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) {
            val network = manager.activeNetworkInfo ?: return false
            return network.isConnected && (network.type == ConnectivityManager.TYPE_WIFI ||
                network.type == ConnectivityManager.TYPE_ETHERNET)
        }
        val caps = manager.getNetworkCapabilities(manager.activeNetwork) ?: return false
        return caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED) ||
            caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ||
            caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)
    }

    // Mobile plans labeled unmetered are still cellular. Unknown routes,
    // including a VPN without an identifiable transport, cannot imply Wi-Fi.
    @Suppress("DEPRECATION")
    private fun downloadNetwork(): Boolean? {
        return try {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) {
                val info = manager.activeNetworkInfo ?: return null
                if (!info.isConnected) return null
                when (info.type) {
                    ConnectivityManager.TYPE_WIFI, ConnectivityManager.TYPE_ETHERNET -> true
                    ConnectivityManager.TYPE_MOBILE -> false
                    else -> null
                }
            } else {
                val caps = manager.getNetworkCapabilities(manager.activeNetwork) ?: return null
                when {
                    caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> false
                    caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ||
                        caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> true
                    else -> null
                }
            }
        } catch (_: SecurityException) {
            null
        }
    }

    private fun stopObserving() {
        val listener = observer ?: return
        observer = null
        runCatching { manager.unregisterNetworkCallback(listener) }
    }

    fun close() {
        stopObserving()
        changes.setStreamHandler(null)
        channel.setMethodCallHandler(null)
    }
}

package app.anime.anime

import android.app.Activity
import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.TrafficStats
import android.os.Build
import android.os.Process
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

class NetworkStatusMethodChannel(context: Context, messenger: BinaryMessenger) {
    private val manager = context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
    private val channel = MethodChannel(messenger, "app.anime.anime/network-status")

    init {
        // A launcher tap must never start a metered live test. Only the
        // isolated QA package, explicitly started for this run, may opt in.
        val liveQa = context.packageName == "app.anime.anime.qa" &&
            (context as? Activity)?.intent?.getBooleanExtra("zelunaLiveQa", false) == true
        channel.setMethodCallHandler { call, result ->
            when {
                call.method == "isUnmetered" -> result.success(isUnmetered())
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

    fun close() = channel.setMethodCallHandler(null)
}

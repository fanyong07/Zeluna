package app.anime.anime

import android.app.ActivityManager
import android.app.ApplicationExitInfo
import android.content.Context
import android.os.Build

/** Only called by Copy playback diagnostics. No crash text, identifiers or traces. */
internal object RecentExitDiagnostic {
    fun read(context: Context): Map<String, Any> {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return emptyMap()
        return try {
            val manager = context.getSystemService(ActivityManager::class.java) ?: return emptyMap()
            val name = context.packageName
            val now = System.currentTimeMillis()
            manager.getHistoricalProcessExitReasons(name, 0, 8).firstNotNullOfOrNull { exit ->
                // Android may also list services and isolated WebView renderers.
                if (exit.processName != name) null else summary(exit.reason, now - exit.timestamp)
            } ?: emptyMap()
        } catch (_: RuntimeException) {
            // Some vendor builds don't expose the OS history. Keep playback diagnostics usable.
            emptyMap()
        }
    }

    fun summary(reason: Int, ageMs: Long): Map<String, Any>? {
        if (ageMs !in 0L until 48L * 60 * 60 * 1000) return null
        val label = when (reason) {
            ApplicationExitInfo.REASON_CRASH -> "crash"
            ApplicationExitInfo.REASON_CRASH_NATIVE -> "native_crash"
            ApplicationExitInfo.REASON_ANR -> "anr"
            ApplicationExitInfo.REASON_LOW_MEMORY -> "low_memory"
            // A signal alone does not distinguish a crash from a system kill.
            ApplicationExitInfo.REASON_SIGNALED -> "signal"
            else -> return null
        }
        return mapOf("recent_exit_reason" to label, "recent_exit_age_min" to ageMs / 60_000L)
    }
}

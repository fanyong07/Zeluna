package app.anime.anime

import android.app.ApplicationExitInfo
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class RecentExitDiagnosticTest {
    @Test fun reportsOnlyCategoryAndRelativeMinutes() {
        for ((reason, category) in mapOf(
            ApplicationExitInfo.REASON_CRASH to "crash",
            ApplicationExitInfo.REASON_CRASH_NATIVE to "native_crash",
            ApplicationExitInfo.REASON_ANR to "anr",
            ApplicationExitInfo.REASON_LOW_MEMORY to "low_memory",
            ApplicationExitInfo.REASON_SIGNALED to "signal",
        )) {
            assertEquals(
                mapOf("recent_exit_reason" to category, "recent_exit_age_min" to 3L),
                RecentExitDiagnostic.summary(reason, 198_000L),
            )
        }
    }

    @Test fun skipsNormalAndUnrelatedExits() {
        assertNull(RecentExitDiagnostic.summary(ApplicationExitInfo.REASON_USER_REQUESTED, 0))
        assertNull(RecentExitDiagnostic.summary(ApplicationExitInfo.REASON_UNKNOWN, 0))
        assertNull(RecentExitDiagnostic.summary(ApplicationExitInfo.REASON_CRASH, -1))
        assertNull(RecentExitDiagnostic.summary(ApplicationExitInfo.REASON_CRASH, 172_800_000L))
    }
}

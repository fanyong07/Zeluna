package app.anime.anime

import android.os.Build
import android.os.Bundle

// Preserve the installed launcher component without an image, timer, or engine handoff.
// Inherit the normal Flutter activity so channels and lifecycle have a single owner.
class SplashActivity : MainActivity() {
    @Suppress("DEPRECATION")
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // Match the home screen's edge-to-edge bounds before Flutter draws.
        // Otherwise the first glyphs move when the navigation bar is restored.
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            window.setDecorFitsSystemWindows(false)
        }
    }
}

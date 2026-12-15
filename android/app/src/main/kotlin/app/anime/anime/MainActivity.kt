package app.anime.anime

import android.content.res.Configuration
import android.os.Build
import android.os.Bundle
import android.view.View
import app.anime.anime.csp.CspMethodChannel
import app.anime.anime.storage.StorageMethodChannel
import app.anime.anime.update.AppUpdateMethodChannel
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec

open class MainActivity : FlutterActivity() {
    private var videoCompatibilityChannel: MethodChannel? = null
    private var nativeVideoSurfaceChannel: NativeVideoSurfaceChannel? = null
    private var cspMethodChannel: CspMethodChannel? = null
    private var networkStatus: NetworkStatusMethodChannel? = null
    private var externalPlayer: ExternalPlayerMethodChannel? = null
    private var pipChannel: PlayerPipMethodChannel? = null
    private var storageMethodChannel: StorageMethodChannel? = null
    private var appUpdateMethodChannel: AppUpdateMethodChannel? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        hideSystemBarsDuringStartup()
    }

    @Suppress("DEPRECATION")
    private fun hideSystemBarsDuringStartup() {
        window.decorView.systemUiVisibility =
            View.SYSTEM_UI_FLAG_LAYOUT_STABLE or
            View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN or
            View.SYSTEM_UI_FLAG_FULLSCREEN or
            View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION or
            View.SYSTEM_UI_FLAG_HIDE_NAVIGATION or
            View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        val app = applicationContext
        videoCompatibilityChannel = MethodChannel(
            messenger,
            "app.anime.anime/video-compatibility",
            StandardMethodCodec.INSTANCE,
            // Historical exit lookup is a binder call, not UI-thread work.
            messenger.makeBackgroundTaskQueue(),
        ).also { channel ->
            channel.setMethodCallHandler { call, result ->
                if (call.method == "requiresSoftwareVideoDecode") {
                    result.success(VideoDecodeCompatibility.requiresSoftwareDecode(
                        Build.SUPPORTED_ABIS.firstOrNull(),
                    ))
                } else if (call.method == "requiresDirectVideoSurface") {
                    result.success(VideoDecodeCompatibility.requiresDirectSurface(
                        Build.VERSION.SDK_INT,
                        Build.SUPPORTED_ABIS.firstOrNull(),
                        Build.HARDWARE,
                        Build.FINGERPRINT,
                        Build.PRODUCT,
                        Build.MODEL,
                    ))
                } else if (call.method == "playbackDiagnostics") {
                    // Local, user-requested diagnostics only. No device identifier.
                    result.success(mapOf(
                        "android_api" to Build.VERSION.SDK_INT,
                        "primary_abi" to (Build.SUPPORTED_ABIS.firstOrNull() ?: "unknown"),
                    ) + RecentExitDiagnostic.read(app))
                } else {
                    result.notImplemented()
                }
            }
        }
        networkStatus = NetworkStatusMethodChannel(this, messenger)
        externalPlayer = ExternalPlayerMethodChannel(this, messenger)
        pipChannel = PlayerPipMethodChannel(this, flutterEngine.dartExecutor.binaryMessenger)
        nativeVideoSurfaceChannel = NativeVideoSurfaceChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            flutterEngine.renderer,
        )
        cspMethodChannel = CspMethodChannel(
            applicationContext,
            flutterEngine.dartExecutor.binaryMessenger,
        )
        storageMethodChannel = StorageMethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
        )
        appUpdateMethodChannel = AppUpdateMethodChannel(
            this,
            flutterEngine.dartExecutor.binaryMessenger,
        )
    }

    override fun onPictureInPictureModeChanged(isInPictureInPictureMode: Boolean, newConfig: Configuration) {
        super.onPictureInPictureModeChanged(isInPictureInPictureMode, newConfig)
        pipChannel?.notifyPipChanged(isInPictureInPictureMode)
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        networkStatus?.close()
        networkStatus = null
        externalPlayer?.close()
        externalPlayer = null
        pipChannel?.close()
        pipChannel = null
        videoCompatibilityChannel?.setMethodCallHandler(null)
        videoCompatibilityChannel = null
        nativeVideoSurfaceChannel?.close()
        nativeVideoSurfaceChannel = null
        cspMethodChannel?.close()
        cspMethodChannel = null
        storageMethodChannel?.close()
        storageMethodChannel = null
        appUpdateMethodChannel?.close()
        appUpdateMethodChannel = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun onDestroy() {
        appUpdateMethodChannel?.close()
        appUpdateMethodChannel = null
        super.onDestroy()
    }
}

package com.audiostream

import android.content.Intent
import com.facebook.react.bridge.ReactApplicationContext
import com.facebook.react.bridge.ReactContextBaseJavaModule
import com.facebook.react.bridge.ReactMethod
import com.facebook.react.bridge.ReadableMap

class AudioCaptureModule(reactContext: ReactApplicationContext) :
    ReactContextBaseJavaModule(reactContext) {

    override fun getName(): String = "AudioCaptureModule"

    @ReactMethod
    fun startCapture(
        projectionCode: Int,
        projectionData: String,
        host: String,
        port: Int,
        options: ReadableMap?
    ) {
        val context = reactApplicationContext
        AudioStreamEventEmitter.emit("info", "[Module] startCapture called: code=$projectionCode, host=$host, port=$port")

        // Retrieve the stored projection intent from the static holder
        val holderCode = MediaProjectionHolder.resultCode
        val holderData = MediaProjectionHolder.resultData
        AudioStreamEventEmitter.emit("info", "[Module] Holder: code=$holderCode, data=${holderData != null}")

        if (holderData == null) {
            AudioStreamEventEmitter.emit("error", "[Module] MediaProjectionHolder.resultData is null — projection was not stored")
            return
        }

        val serviceIntent = Intent(context, AudioStreamService::class.java).apply {
            putExtra(AudioStreamService.EXTRA_RESULT_CODE, holderCode)
            putExtra(AudioStreamService.EXTRA_HOST, host)
            putExtra(AudioStreamService.EXTRA_PORT, port)

            if (options != null) {
                if (options.hasKey("sampleRate")) {
                    putExtra(AudioStreamService.EXTRA_SAMPLE_RATE, options.getInt("sampleRate"))
                }
                if (options.hasKey("channels")) {
                    putExtra(AudioStreamService.EXTRA_CHANNELS, options.getInt("channels"))
                }
                if (options.hasKey("frameSize")) {
                    putExtra(AudioStreamService.EXTRA_FRAME_SIZE, options.getInt("frameSize"))
                }
                if (options.hasKey("packetPacing")) {
                    putExtra(AudioStreamService.EXTRA_PACKET_PACING, options.getBoolean("packetPacing"))
                }
                if (options.hasKey("repeatPackets")) {
                    putExtra(AudioStreamService.EXTRA_REPEAT_PACKETS, options.getInt("repeatPackets"))
                }
                if (options.hasKey("verboseLogging")) {
                    putExtra(AudioStreamService.EXTRA_VERBOSE_LOGGING, options.getBoolean("verboseLogging"))
                }
                if (options.hasKey("volume")) {
                    putExtra(AudioStreamService.EXTRA_VOLUME, options.getInt("volume"))
                }
                if (options.hasKey("logScaling")) {
                    putExtra(AudioStreamService.EXTRA_LOG_SCALING, options.getBoolean("logScaling"))
                }
                if (options.hasKey("muteLocal")) {
                    putExtra(AudioStreamService.EXTRA_MUTE_LOCAL, options.getBoolean("muteLocal"))
                }
            }
        }

        try {
            context.startForegroundService(serviceIntent)
            AudioStreamEventEmitter.emit("info", "[Module] startForegroundService called")
        } catch (e: Exception) {
            AudioStreamEventEmitter.emit("error", "[Module] startForegroundService failed: ${e.message}")
        }
    }

    @ReactMethod
    fun updateVolume(volume: Int, logScaling: Boolean) {
        val svc = AudioStreamService.instance
        if (svc == null) {
            AudioStreamEventEmitter.emit("warn", "[Module] updateVolume: service not running")
            return
        }
        svc.applyVolume(volume, logScaling)
        svc.syncMediaSessionVolume(volume)
    }

    @ReactMethod
    fun stopCapture() {
        AudioStreamEventEmitter.emit("info", "[Module] stopCapture called")
        val context = reactApplicationContext
        val serviceIntent = Intent(context, AudioStreamService::class.java)
        context.stopService(serviceIntent)
    }
}

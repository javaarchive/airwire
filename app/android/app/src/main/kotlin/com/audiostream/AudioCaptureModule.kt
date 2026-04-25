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
        AudioStreamEventEmitter.emit("info", "[Module] projectionData length=${projectionData.length}")

        val resultData: Intent
        try {
            resultData = Intent.parseUri(projectionData, 0)
            AudioStreamEventEmitter.emit("info", "[Module] Intent.parseUri success, action=${resultData.action}, extras=${resultData.extras?.keySet()}")
        } catch (e: Exception) {
            AudioStreamEventEmitter.emit("error", "[Module] Intent.parseUri failed: ${e.message}")
            return
        }

        val serviceIntent = Intent(context, AudioStreamService::class.java).apply {
            putExtra(AudioStreamService.EXTRA_RESULT_CODE, projectionCode)
            putExtra(AudioStreamService.EXTRA_RESULT_DATA, resultData)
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
    fun stopCapture() {
        AudioStreamEventEmitter.emit("info", "[Module] stopCapture called")
        val context = reactApplicationContext
        val serviceIntent = Intent(context, AudioStreamService::class.java)
        context.stopService(serviceIntent)
    }
}

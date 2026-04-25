package com.audiostream

import com.facebook.react.bridge.Arguments
import com.facebook.react.bridge.ReactApplicationContext
import com.facebook.react.bridge.ReactContextBaseJavaModule
import com.facebook.react.bridge.ReactMethod
import com.facebook.react.modules.core.DeviceEventManagerModule

class AudioStreamEventEmitter(private val reactContext: ReactApplicationContext) :
    ReactContextBaseJavaModule(reactContext) {

    companion object {
        const val EVENT_NAME = "AudioStreamLog"
        private var instance: AudioStreamEventEmitter? = null

        fun emit(level: String, message: String) {
            val inst = instance ?: return
            val ctx = inst.reactContext
            if (!ctx.hasActiveReactInstance()) return
            val params = Arguments.createMap().apply {
                putString("level", level)
                putString("message", message)
                putDouble("timestamp", System.currentTimeMillis().toDouble())
            }
            ctx.getJSModule(DeviceEventManagerModule.RCTDeviceEventEmitter::class.java)
                .emit(EVENT_NAME, params)
        }
    }

    init {
        instance = this
    }

    override fun getName(): String = "AudioStreamEventEmitter"

    @ReactMethod
    fun addListener(eventName: String) {
        // Required for RN event emitter
    }

    @ReactMethod
    fun removeListeners(count: Int) {
        // Required for RN event emitter
    }
}

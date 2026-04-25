package com.audiostream

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.media.projection.MediaProjectionManager
import com.facebook.react.bridge.ActivityEventListener
import com.facebook.react.bridge.Arguments
import com.facebook.react.bridge.Promise
import com.facebook.react.bridge.ReactApplicationContext
import com.facebook.react.bridge.ReactContextBaseJavaModule
import com.facebook.react.bridge.ReactMethod

class MediaProjectionModule(reactContext: ReactApplicationContext) :
    ReactContextBaseJavaModule(reactContext), ActivityEventListener {

    companion object {
        private const val REQUEST_MEDIA_PROJECTION = 1001
    }

    private var pendingPromise: Promise? = null

    init {
        reactContext.addActivityEventListener(this)
    }

    override fun getName(): String = "MediaProjectionModule"

    @ReactMethod
    fun requestMediaProjection(promise: Promise) {
        val activity = reactApplicationContext.currentActivity
        if (activity == null) {
            promise.reject("NO_ACTIVITY", "Activity is not available")
            return
        }

        pendingPromise = promise

        val projectionManager =
            activity.getSystemService(Context.MEDIA_PROJECTION_SERVICE) as MediaProjectionManager
        val captureIntent = projectionManager.createScreenCaptureIntent()
        activity.startActivityForResult(captureIntent, REQUEST_MEDIA_PROJECTION)
    }

    override fun onActivityResult(
        activity: Activity,
        requestCode: Int,
        resultCode: Int,
        data: Intent?
    ) {
        if (requestCode != REQUEST_MEDIA_PROJECTION) return

        val promise = pendingPromise ?: return
        pendingPromise = null

        if (resultCode != Activity.RESULT_OK || data == null) {
            promise.reject("USER_DENIED", "User denied media projection permission")
            return
        }

        // Store the raw intent in the static holder so the service can access it
        // directly without lossy URI serialization
        MediaProjectionHolder.store(resultCode, data)

        val result = Arguments.createMap().apply {
            putInt("code", resultCode)
            // Pass a token; the actual intent is in MediaProjectionHolder
            putString("data", "holder")
        }
        promise.resolve(result)
    }

    override fun onNewIntent(intent: Intent) {
        // Not needed
    }
}

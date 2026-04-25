package com.audiostream

import android.content.Intent

object MediaProjectionHolder {
    var resultCode: Int = 0
    var resultData: Intent? = null

    fun store(code: Int, data: Intent) {
        resultCode = code
        resultData = data
    }

    fun clear() {
        resultCode = 0
        resultData = null
    }
}

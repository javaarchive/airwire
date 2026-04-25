package com.audiostream

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.database.ContentObserver
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioPlaybackCaptureConfiguration
import android.media.AudioRecord
import android.media.MediaMetadata
import android.media.VolumeProvider
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionManager
import android.media.session.MediaSession
import android.media.session.PlaybackState
import android.net.wifi.WifiManager
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.provider.Settings
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.nio.ByteBuffer
import java.nio.ByteOrder

class AudioStreamService : Service() {

    companion object {
        const val CHANNEL_ID = "audio_capture"
        const val NOTIFICATION_ID = 1

        const val EXTRA_RESULT_CODE = "resultCode"
        const val EXTRA_HOST = "host"
        const val EXTRA_PORT = "port"
        const val EXTRA_SAMPLE_RATE = "sampleRate"
        const val EXTRA_CHANNELS = "channels"
        const val EXTRA_FRAME_SIZE = "frameSize"
        const val EXTRA_PACKET_PACING = "packetPacing"
        const val EXTRA_REPEAT_PACKETS = "repeatPackets"
        const val EXTRA_VERBOSE_LOGGING = "verboseLogging"
        const val EXTRA_VOLUME = "volume"
        const val EXTRA_LOG_SCALING = "logScaling"
        const val EXTRA_MUTE_LOCAL = "muteLocal"

        const val SIGNATURE_BYTE_1: Byte = 13
        const val SIGNATURE_BYTE_2: Byte = 37
        const val SIGNATURE_SIZE = 2
        const val PACKET_ID_SIZE = 8

        @Volatile
        var instance: AudioStreamService? = null
            private set

        private fun log(level: String, message: String) {
            AudioStreamEventEmitter.emit(level, message)
        }
    }

    private var mediaProjection: MediaProjection? = null
    private var audioRecord: AudioRecord? = null
    private var udpSocket: DatagramSocket? = null
    private var streamThread: Thread? = null
    @Volatile private var isStreaming = false
    @Volatile var currentGain: Float = 1.0f
    @Volatile var currentLogScaling: Boolean = false

    private var wakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null

    private var audioManager: AudioManager? = null
    private var savedVolume: Int = -1
    private var didMute = false

    private var mediaSession: MediaSession? = null
    private var volumeProvider: VolumeProvider? = null

    // Fallback: watch system volume changes in case VolumeProvider callbacks
    // are not fired (known Android 12+ issue)
    private var volumeObserver: ContentObserver? = null
    private var lastObservedSystemVol: Int = -1
    private var systemMaxVol: Int = 15

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        instance = this
        createNotificationChannel()
        audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager
        systemMaxVol = audioManager?.getStreamMaxVolume(AudioManager.STREAM_MUSIC) ?: 15
        log("info", "[Service] onCreate")
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        log("info", "[Service] onStartCommand")

        if (intent == null) {
            log("error", "[Service] Intent is null, stopping")
            stopSelf()
            return START_NOT_STICKY
        }

        val resultCode = intent.getIntExtra(EXTRA_RESULT_CODE, -1)
        val host = intent.getStringExtra(EXTRA_HOST) ?: "192.168.1.1"
        val port = intent.getIntExtra(EXTRA_PORT, 5005)
        val sampleRate = intent.getIntExtra(EXTRA_SAMPLE_RATE, 48000)
        val channels = intent.getIntExtra(EXTRA_CHANNELS, 2)
        val frameSize = intent.getIntExtra(EXTRA_FRAME_SIZE, 480)
        val packetPacing = intent.getBooleanExtra(EXTRA_PACKET_PACING, true)
        val repeatPackets = intent.getIntExtra(EXTRA_REPEAT_PACKETS, 1)
        val verboseLogging = intent.getBooleanExtra(EXTRA_VERBOSE_LOGGING, false)
        val volume = intent.getIntExtra(EXTRA_VOLUME, 100)
        val logScaling = intent.getBooleanExtra(EXTRA_LOG_SCALING, false)
        val muteLocal = intent.getBooleanExtra(EXTRA_MUTE_LOCAL, false)

        currentLogScaling = logScaling

        val resultData = MediaProjectionHolder.resultData
        val holderCode = MediaProjectionHolder.resultCode

        log("info", "[Service] holderCode=$holderCode, resultData=${resultData != null}, host=$host, port=$port")
        log("info", "[Service] sampleRate=$sampleRate, channels=$channels, frameSize=$frameSize, pacing=$packetPacing, repeat=$repeatPackets, muteLocal=$muteLocal")

        if (resultData == null) {
            log("error", "[Service] resultData from holder is null! Cannot get MediaProjection")
            stopSelf()
            return START_NOT_STICKY
        }

        setupMediaSession(volume, logScaling)

        try {
            val notification = buildNotification()
            startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION)
            log("info", "[Service] Foreground started")
        } catch (e: Exception) {
            log("error", "[Service] startForeground failed: ${e.message}")
            stopSelf()
            return START_NOT_STICKY
        }

        try {
            val projectionManager = getSystemService(MEDIA_PROJECTION_SERVICE) as MediaProjectionManager
            mediaProjection = projectionManager.getMediaProjection(holderCode, resultData)
            log("info", "[Service] MediaProjection obtained: ${mediaProjection != null}")
            MediaProjectionHolder.clear()
        } catch (e: Exception) {
            log("error", "[Service] getMediaProjection failed: ${e.message}")
            stopSelf()
            return START_NOT_STICKY
        }

        if (mediaProjection == null) {
            log("error", "[Service] MediaProjection is null after getMediaProjection")
            stopSelf()
            return START_NOT_STICKY
        }

        acquireWakeLock()
        acquireWifiLock()

        if (muteLocal) {
            muteLocalAudio()
        }

        // Start fallback volume observer
        startVolumeObserver(volume)

        startStreaming(host, port, sampleRate, channels, frameSize, packetPacing, repeatPackets, verboseLogging, volume, logScaling)

        return START_NOT_STICKY
    }

    private fun acquireWakeLock() {
        try {
            val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
            wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "airwire::streaming").apply {
                acquire()
            }
            log("info", "[Service] Wake lock acquired")
        } catch (e: Exception) {
            log("warn", "[Service] Wake lock failed: ${e.message}")
        }
    }

    private fun acquireWifiLock() {
        try {
            val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
            @Suppress("DEPRECATION")
            wifiLock = wm.createWifiLock(WifiManager.WIFI_MODE_FULL_HIGH_PERF, "airwire::streaming").apply {
                acquire()
            }
            log("info", "[Service] Wi-Fi lock acquired")
        } catch (e: Exception) {
            log("warn", "[Service] Wi-Fi lock failed: ${e.message}")
        }
    }

    private fun muteLocalAudio() {
        try {
            val am = audioManager ?: return
            savedVolume = am.getStreamVolume(AudioManager.STREAM_MUSIC)
            am.setStreamVolume(AudioManager.STREAM_MUSIC, 0, 0)
            didMute = true
            log("info", "[Service] Local audio muted (saved volume=$savedVolume)")
        } catch (e: Exception) {
            log("warn", "[Service] Mute failed: ${e.message}")
        }
    }

    private fun restoreLocalAudio() {
        if (!didMute) return
        try {
            val am = audioManager ?: return
            if (savedVolume >= 0) {
                am.setStreamVolume(AudioManager.STREAM_MUSIC, savedVolume, 0)
            }
            didMute = false
            log("info", "[Service] Local audio restored to $savedVolume")
        } catch (e: Exception) {
            log("warn", "[Service] Unmute failed: ${e.message}")
        }
    }

    private fun setupMediaSession(initialVolume: Int, logScaling: Boolean) {
        try {
            mediaSession = MediaSession(this, "AirwireStreamer").apply {
                // Set metadata so the system treats this as a real media session
                setMetadata(
                    MediaMetadata.Builder()
                        .putString(MediaMetadata.METADATA_KEY_TITLE, "Airwire Streamer")
                        .putString(MediaMetadata.METADATA_KEY_ARTIST, "Streaming audio")
                        .putLong(MediaMetadata.METADATA_KEY_DURATION, -1L)
                        .build()
                )

                setPlaybackState(
                    PlaybackState.Builder()
                        .setState(PlaybackState.STATE_PLAYING, 0, 1.0f)
                        .setActions(
                            PlaybackState.ACTION_PLAY or
                            PlaybackState.ACTION_STOP or
                            PlaybackState.ACTION_PAUSE
                        )
                        .build()
                )

                // Set a callback for media button events
                setCallback(object : MediaSession.Callback() {
                    override fun onPlay() {
                        log("info", "[MediaSession] onPlay callback")
                    }
                    override fun onStop() {
                        log("info", "[MediaSession] onStop callback")
                    }
                    override fun onPause() {
                        log("info", "[MediaSession] onPause callback")
                    }
                }, Handler(Looper.getMainLooper()))

                val vp = object : VolumeProvider(
                    VOLUME_CONTROL_ABSOLUTE,
                    100,
                    initialVolume.coerceIn(0, 100)
                ) {
                    override fun onSetVolumeTo(volume: Int) {
                        val clamped = volume.coerceIn(0, 100)
                        log("info", "[VolumeProvider] onSetVolumeTo: $clamped")
                        setCurrentVolume(clamped)
                        applyVolume(clamped, currentLogScaling)
                        AudioStreamEventEmitter.emit("volume_change", clamped.toString())
                    }

                    override fun onAdjustVolume(direction: Int) {
                        val current = currentVolume
                        val newVol = when (direction) {
                            AudioManager.ADJUST_RAISE -> (current + 5).coerceAtMost(100)
                            AudioManager.ADJUST_LOWER -> (current - 5).coerceAtLeast(0)
                            AudioManager.ADJUST_MUTE -> 0
                            AudioManager.ADJUST_UNMUTE -> current
                            else -> current
                        }
                        log("info", "[VolumeProvider] onAdjustVolume: direction=$direction, $current->$newVol")
                        setCurrentVolume(newVol)
                        applyVolume(newVol, currentLogScaling)
                        AudioStreamEventEmitter.emit("volume_change", newVol.toString())
                    }
                }
                volumeProvider = vp
                setPlaybackToRemote(vp)
                isActive = true
            }
            log("info", "[Service] MediaSession created and active")
        } catch (e: Exception) {
            log("warn", "[Service] MediaSession setup failed: ${e.message}")
        }
    }

    /**
     * Fallback: If VolumeProvider callbacks don't fire (Android 12+ bug),
     * observe system STREAM_MUSIC volume changes and map them to our gain.
     * When the user drags the system "cast" slider, on broken Android versions
     * it changes STREAM_MUSIC directly instead of calling VolumeProvider.
     */
    private fun startVolumeObserver(initialAppVolume: Int) {
        val am = audioManager ?: return
        lastObservedSystemVol = am.getStreamVolume(AudioManager.STREAM_MUSIC)

        val handler = Handler(Looper.getMainLooper())
        volumeObserver = object : ContentObserver(handler) {
            override fun onChange(selfChange: Boolean) {
                val newSysVol = am.getStreamVolume(AudioManager.STREAM_MUSIC)
                if (newSysVol != lastObservedSystemVol) {
                    val delta = newSysVol - lastObservedSystemVol
                    lastObservedSystemVol = newSysVol

                    // Map system volume (0..systemMaxVol) to app volume (0..100)
                    val appVol = ((newSysVol.toFloat() / systemMaxVol.toFloat()) * 100).toInt().coerceIn(0, 100)
                    log("info", "[VolumeObserver] System vol changed: $newSysVol/$systemMaxVol -> appVol=$appVol (delta=$delta)")
                    applyVolume(appVol, currentLogScaling)
                    syncMediaSessionVolume(appVol)
                    AudioStreamEventEmitter.emit("volume_change", appVol.toString())
                }
            }
        }

        contentResolver.registerContentObserver(
            Settings.System.CONTENT_URI,
            true,
            volumeObserver!!
        )
        log("info", "[Service] Volume observer registered (sysVol=$lastObservedSystemVol/$systemMaxVol)")
    }

    fun applyVolume(volume: Int, logScaling: Boolean) {
        val clamped = volume.coerceIn(0, 100)
        currentLogScaling = logScaling
        currentGain = if (logScaling) {
            if (clamped == 0) 0.0f
            else (Math.log10(1.0 + (clamped / 100.0) * 9.0) / Math.log10(10.0)).toFloat()
        } else {
            clamped / 100.0f
        }
    }

    fun syncMediaSessionVolume(volume: Int) {
        volumeProvider?.setCurrentVolume(volume.coerceIn(0, 100))
    }

    private fun createNotificationChannel() {
        val channel = NotificationChannel(
            CHANNEL_ID,
            "Audio Capture",
            NotificationManager.IMPORTANCE_LOW
        ).apply {
            description = "Streaming audio"
        }
        val manager = getSystemService(NotificationManager::class.java)
        manager.createNotificationChannel(channel)
    }

    private fun buildNotification(): Notification {
        val builder = Notification.Builder(this, CHANNEL_ID)
            .setContentTitle("Airwire Streamer")
            .setContentText("Streaming audio")
            .setSmallIcon(android.R.drawable.ic_media_play)
            .setOngoing(true)

        val session = mediaSession
        if (session != null) {
            builder.setStyle(
                Notification.MediaStyle()
                    .setMediaSession(session.sessionToken)
            )
        }

        return builder.build()
    }

    private fun startStreaming(
        host: String,
        port: Int,
        sampleRate: Int,
        channels: Int,
        frameSize: Int,
        packetPacing: Boolean,
        repeatPackets: Int,
        verboseLogging: Boolean,
        volume: Int,
        logScaling: Boolean
    ) {
        val projection = mediaProjection
        if (projection == null) {
            log("error", "[Stream] mediaProjection is null in startStreaming")
            return
        }

        val channelMask = if (channels == 1) {
            AudioFormat.CHANNEL_IN_MONO
        } else {
            AudioFormat.CHANNEL_IN_STEREO
        }

        try {
            val captureConfig = AudioPlaybackCaptureConfiguration.Builder(projection)
                .addMatchingUsage(AudioAttributes.USAGE_MEDIA)
                .build()
            log("info", "[Stream] AudioPlaybackCaptureConfig built")

            val minBufSize = AudioRecord.getMinBufferSize(
                sampleRate,
                channelMask,
                AudioFormat.ENCODING_PCM_16BIT
            )
            val bufferSize = minBufSize.coerceAtLeast(frameSize * channels * 2 * 2)
            log("info", "[Stream] minBufSize=$minBufSize, bufferSize=$bufferSize")

            audioRecord = AudioRecord.Builder()
                .setAudioPlaybackCaptureConfig(captureConfig)
                .setAudioFormat(
                    AudioFormat.Builder()
                        .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                        .setSampleRate(sampleRate)
                        .setChannelMask(channelMask)
                        .build()
                )
                .setBufferSizeInBytes(bufferSize)
                .build()

            val state = audioRecord?.state
            log("info", "[Stream] AudioRecord state=$state (1=initialized)")

            if (state != AudioRecord.STATE_INITIALIZED) {
                log("error", "[Stream] AudioRecord failed to initialize (state=$state)")
                return
            }
        } catch (e: Exception) {
            log("error", "[Stream] AudioRecord build failed: ${e.message}")
            return
        }

        try {
            udpSocket = DatagramSocket()
            log("info", "[Stream] DatagramSocket opened on local port ${udpSocket?.localPort}")
        } catch (e: Exception) {
            log("error", "[Stream] DatagramSocket creation failed: ${e.message}")
            return
        }

        val targetAddress: InetAddress
        try {
            targetAddress = InetAddress.getByName(host)
            log("info", "[Stream] Resolved target: ${targetAddress.hostAddress}")
        } catch (e: Exception) {
            log("error", "[Stream] DNS resolution failed for '$host': ${e.message}")
            return
        }

        isStreaming = true
        audioRecord?.startRecording()
        val recState = audioRecord?.recordingState
        log("info", "[Stream] AudioRecord recordingState=$recState (3=recording)")

        applyVolume(volume, logScaling)
        log("info", "[Stream] Initial volume=$volume%, logScaling=$logScaling, gain=$currentGain")

        val readBuffer = ShortArray(frameSize * channels)

        streamThread = Thread({
            log("info", "[Thread] Streaming thread started")
            var nextPacketId: Long = -1L
            var totalPacketsSent: Long = 0
            var totalReadErrors: Long = 0

            while (isStreaming) {
                val shortsRead: Int
                try {
                    shortsRead = audioRecord?.read(readBuffer, 0, readBuffer.size) ?: -1
                } catch (e: Exception) {
                    log("error", "[Thread] AudioRecord.read exception: ${e.message}")
                    break
                }

                if (shortsRead < 0) {
                    totalReadErrors++
                    if (totalReadErrors <= 5) {
                        log("warn", "[Thread] AudioRecord.read returned $shortsRead (error)")
                    }
                    continue
                }
                if (shortsRead == 0) continue

                val gain = currentGain
                if (gain < 1.0f) {
                    for (s in 0 until shortsRead) {
                        readBuffer[s] = (readBuffer[s] * gain).toInt().coerceIn(Short.MIN_VALUE.toInt(), Short.MAX_VALUE.toInt()).toShort()
                    }
                }

                val pcmBytes = ByteArray(shortsRead * 2)
                ByteBuffer.wrap(pcmBytes).order(ByteOrder.LITTLE_ENDIAN).asShortBuffer().put(readBuffer, 0, shortsRead)

                val packetIdBytes = if (packetPacing) PACKET_ID_SIZE else 0
                val packet = ByteArray(SIGNATURE_SIZE + packetIdBytes + pcmBytes.size)
                var offset = 0

                packet[offset++] = SIGNATURE_BYTE_1
                packet[offset++] = SIGNATURE_BYTE_2

                if (packetPacing) {
                    ByteBuffer.wrap(packet, offset, PACKET_ID_SIZE)
                        .order(ByteOrder.BIG_ENDIAN)
                        .putLong(nextPacketId)
                    offset += PACKET_ID_SIZE
                }

                System.arraycopy(pcmBytes, 0, packet, offset, pcmBytes.size)

                val datagram = DatagramPacket(packet, packet.size, targetAddress, port)

                for (i in 0 until repeatPackets) {
                    try {
                        udpSocket?.send(datagram)
                        totalPacketsSent++
                    } catch (e: Exception) {
                        if (isStreaming) {
                            log("error", "[Thread] UDP send failed: ${e.message}")
                        }
                        if (!isStreaming) break
                    }
                }

                if (packetPacing) {
                    nextPacketId++
                    if (nextPacketId > Long.MAX_VALUE - 16) {
                        nextPacketId = -2L
                    }
                }

                if (verboseLogging && totalPacketsSent > 0 && totalPacketsSent % 500 == 0L) {
                    log("info", "[Thread] Sent $totalPacketsSent packets (${packet.size} bytes each)")
                }
            }

            log("info", "[Thread] Streaming thread exiting. Total packets sent: $totalPacketsSent, read errors: $totalReadErrors")
        }, "airwire-udp-sender")

        streamThread?.start()
    }

    override fun onDestroy() {
        log("info", "[Service] onDestroy")
        isStreaming = false

        streamThread?.join(2000)
        streamThread = null

        try { udpSocket?.close() } catch (_: Exception) {}
        udpSocket = null

        try {
            audioRecord?.stop()
            audioRecord?.release()
        } catch (_: Exception) {}
        audioRecord = null

        try { mediaProjection?.stop() } catch (_: Exception) {}
        mediaProjection = null

        try {
            mediaSession?.isActive = false
            mediaSession?.release()
        } catch (_: Exception) {}
        mediaSession = null
        volumeProvider = null

        // Unregister volume observer
        try {
            volumeObserver?.let { contentResolver.unregisterContentObserver(it) }
        } catch (_: Exception) {}
        volumeObserver = null

        restoreLocalAudio()

        try {
            if (wakeLock?.isHeld == true) wakeLock?.release()
        } catch (_: Exception) {}
        wakeLock = null

        try {
            if (wifiLock?.isHeld == true) wifiLock?.release()
        } catch (_: Exception) {}
        wifiLock = null

        instance = null

        log("info", "[Service] All resources released")

        super.onDestroy()
    }
}

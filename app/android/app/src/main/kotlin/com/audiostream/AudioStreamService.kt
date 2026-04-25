package com.audiostream

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioPlaybackCaptureConfiguration
import android.media.AudioRecord
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionManager
import android.os.IBinder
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

        // Airwire protocol signature bytes
        const val SIGNATURE_BYTE_1: Byte = 13
        const val SIGNATURE_BYTE_2: Byte = 37
        const val SIGNATURE_SIZE = 2
        const val PACKET_ID_SIZE = 8

        private fun log(level: String, message: String) {
            AudioStreamEventEmitter.emit(level, message)
        }
    }

    private var mediaProjection: MediaProjection? = null
    private var audioRecord: AudioRecord? = null
    private var udpSocket: DatagramSocket? = null
    private var streamThread: Thread? = null
    @Volatile private var isStreaming = false

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        createNotificationChannel()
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

        // Get the projection result data from the static holder
        val resultData = MediaProjectionHolder.resultData
        val holderCode = MediaProjectionHolder.resultCode

        log("info", "[Service] resultCode=$resultCode, holderCode=$holderCode, resultData=${resultData != null}, host=$host, port=$port")
        log("info", "[Service] sampleRate=$sampleRate, channels=$channels, frameSize=$frameSize, pacing=$packetPacing, repeat=$repeatPackets")

        if (resultData == null) {
            log("error", "[Service] resultData from holder is null! Cannot get MediaProjection")
            stopSelf()
            return START_NOT_STICKY
        }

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

            // Clear the holder now that we've consumed it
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

        startStreaming(host, port, sampleRate, channels, frameSize, packetPacing, repeatPackets, verboseLogging, volume, logScaling)

        return START_NOT_STICKY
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
        return Notification.Builder(this, CHANNEL_ID)
            .setContentTitle("Audio Stream")
            .setContentText("Streaming audio")
            .setSmallIcon(android.R.drawable.ic_media_play)
            .setOngoing(true)
            .build()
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

        // Compute volume gain factor
        val clampedVolume = volume.coerceIn(0, 100)
        val gain: Float = if (logScaling) {
            // Logarithmic: map 0-100 linearly to a log curve
            // At 0 -> 0.0, at 100 -> 1.0, with perceptual scaling
            if (clampedVolume == 0) 0.0f
            else (Math.log10(1.0 + (clampedVolume / 100.0) * 9.0) / Math.log10(10.0)).toFloat()
        } else {
            clampedVolume / 100.0f
        }
        log("info", "[Stream] Volume=$clampedVolume%, logScaling=$logScaling, gain=$gain")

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

                // Apply volume gain to samples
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

        super.onDestroy()
    }
}

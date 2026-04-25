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
        const val EXTRA_RESULT_DATA = "resultData"
        const val EXTRA_HOST = "host"
        const val EXTRA_PORT = "port"
        const val EXTRA_SAMPLE_RATE = "sampleRate"
        const val EXTRA_CHANNELS = "channels"
        const val EXTRA_FRAME_SIZE = "frameSize"
        const val EXTRA_PACKET_PACING = "packetPacing"
        const val EXTRA_REPEAT_PACKETS = "repeatPackets"

        // Airwire protocol signature bytes
        const val SIGNATURE_BYTE_1: Byte = 13
        const val SIGNATURE_BYTE_2: Byte = 37
        const val SIGNATURE_SIZE = 2
        const val PACKET_ID_SIZE = 8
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
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent == null) {
            stopSelf()
            return START_NOT_STICKY
        }

        val resultCode = intent.getIntExtra(EXTRA_RESULT_CODE, -1)
        val resultData: Intent? = intent.getParcelableExtra(EXTRA_RESULT_DATA, Intent::class.java)
        val host = intent.getStringExtra(EXTRA_HOST) ?: "192.168.1.1"
        val port = intent.getIntExtra(EXTRA_PORT, 5005)
        val sampleRate = intent.getIntExtra(EXTRA_SAMPLE_RATE, 48000)
        val channels = intent.getIntExtra(EXTRA_CHANNELS, 2)
        val frameSize = intent.getIntExtra(EXTRA_FRAME_SIZE, 480)
        val packetPacing = intent.getBooleanExtra(EXTRA_PACKET_PACING, true)
        val repeatPackets = intent.getIntExtra(EXTRA_REPEAT_PACKETS, 1)

        val notification = buildNotification()
        startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION)

        val projectionManager = getSystemService(MEDIA_PROJECTION_SERVICE) as MediaProjectionManager
        mediaProjection = projectionManager.getMediaProjection(resultCode, resultData!!)

        startStreaming(host, port, sampleRate, channels, frameSize, packetPacing, repeatPackets)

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
        repeatPackets: Int
    ) {
        val projection = mediaProjection ?: return

        val channelMask = if (channels == 1) {
            AudioFormat.CHANNEL_IN_MONO
        } else {
            AudioFormat.CHANNEL_IN_STEREO
        }

        val captureConfig = AudioPlaybackCaptureConfiguration.Builder(projection)
            .addMatchingUsage(AudioAttributes.USAGE_MEDIA)
            .build()

        val bufferSize = AudioRecord.getMinBufferSize(
            sampleRate,
            channelMask,
            AudioFormat.ENCODING_PCM_16BIT
        ).coerceAtLeast(frameSize * channels * 2 * 2)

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

        udpSocket = DatagramSocket()
        val targetAddress = InetAddress.getByName(host)

        isStreaming = true
        audioRecord?.startRecording()

        // PCM frame: frameSize samples * channels * 2 bytes per sample
        val pcmFrameBytes = frameSize * channels * 2
        val readBuffer = ShortArray(frameSize * channels)

        streamThread = Thread({
            var nextPacketId: Long = -1L

            while (isStreaming) {
                val shortsRead = audioRecord?.read(readBuffer, 0, readBuffer.size) ?: -1
                if (shortsRead <= 0) continue

                // Convert shorts to little-endian bytes (airwire PCM codec format)
                val pcmBytes = ByteArray(shortsRead * 2)
                ByteBuffer.wrap(pcmBytes).order(ByteOrder.LITTLE_ENDIAN).asShortBuffer().put(readBuffer, 0, shortsRead)

                // Build airwire packet: signature + [packet_id] + pcm data
                val packetIdBytes = if (packetPacing) PACKET_ID_SIZE else 0
                val packet = ByteArray(SIGNATURE_SIZE + packetIdBytes + pcmBytes.size)
                var offset = 0

                // Signature
                packet[offset++] = SIGNATURE_BYTE_1
                packet[offset++] = SIGNATURE_BYTE_2

                // Packet ID (big-endian i64) if pacing enabled
                if (packetPacing) {
                    ByteBuffer.wrap(packet, offset, PACKET_ID_SIZE)
                        .order(ByteOrder.BIG_ENDIAN)
                        .putLong(nextPacketId)
                    offset += PACKET_ID_SIZE
                }

                // PCM audio data
                System.arraycopy(pcmBytes, 0, packet, offset, pcmBytes.size)

                val datagram = DatagramPacket(packet, packet.size, targetAddress, port)

                for (i in 0 until repeatPackets) {
                    try {
                        udpSocket?.send(datagram)
                    } catch (e: Exception) {
                        // Socket might be closed during shutdown
                        if (!isStreaming) break
                    }
                }

                if (packetPacing) {
                    nextPacketId++
                    if (nextPacketId > Long.MAX_VALUE - 16) {
                        nextPacketId = -2L
                    }
                }
            }
        }, "airwire-udp-sender")

        streamThread?.start()
    }

    override fun onDestroy() {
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

package vn.c4studio.ndiscreen

import android.annotation.SuppressLint
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioPlaybackCaptureConfiguration
import android.media.AudioRecord
import android.media.MediaRecorder
import android.media.projection.MediaProjection
import android.os.Build
import android.util.Log

/**
 * Thu âm thanh: âm thanh ứng dụng (Android 10+, qua MediaProjection) hoặc micro.
 * PCM 16-bit, 48 kHz; âm thanh ứng dụng stereo, micro mono.
 */
class AudioCapture(
    projection: MediaProjection,
    useMic: Boolean,
    private val onPcm: (pcm: ShortArray, frames: Int, channels: Int, rate: Int, ptsUs: Long) -> Unit,
) {
    val sampleRate = 48_000
    val channels: Int = if (useMic) 1 else 2
    private val record: AudioRecord
    @Volatile private var running = false
    private var thread: Thread? = null

    init {
        val mask = if (channels == 2) AudioFormat.CHANNEL_IN_STEREO else AudioFormat.CHANNEL_IN_MONO
        val format = AudioFormat.Builder()
            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
            .setSampleRate(sampleRate)
            .setChannelMask(mask)
            .build()
        val minBuf = AudioRecord.getMinBufferSize(sampleRate, mask, AudioFormat.ENCODING_PCM_16BIT)
        val bufSize = maxOf(minBuf, 1024 * channels * 2 * 4)
        record = build(projection, useMic, format, bufSize)
    }

    @SuppressLint("MissingPermission")
    private fun build(projection: MediaProjection, useMic: Boolean, format: AudioFormat, bufSize: Int): AudioRecord {
        if (!useMic && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val cfg = AudioPlaybackCaptureConfiguration.Builder(projection)
                .addMatchingUsage(AudioAttributes.USAGE_MEDIA)
                .addMatchingUsage(AudioAttributes.USAGE_GAME)
                .addMatchingUsage(AudioAttributes.USAGE_UNKNOWN)
                .build()
            return AudioRecord.Builder()
                .setAudioPlaybackCaptureConfig(cfg)
                .setAudioFormat(format)
                .setBufferSizeInBytes(bufSize)
                .build()
        }
        return AudioRecord.Builder()
            .setAudioSource(MediaRecorder.AudioSource.MIC)
            .setAudioFormat(format)
            .setBufferSizeInBytes(bufSize)
            .build()
    }

    fun start() {
        if (record.state != AudioRecord.STATE_INITIALIZED) {
            Log.w("C4Audio", "AudioRecord chưa sẵn sàng")
            return
        }
        running = true
        record.startRecording()
        thread = Thread({
            val frames = 1024
            val buf = ShortArray(frames * channels)
            while (running) {
                val n = record.read(buf, 0, buf.size)
                if (n <= 0) continue
                val got = n / channels
                // Thời điểm mẫu đầu tiên ≈ bây giờ trừ thời lượng khối vừa đọc
                val pts = System.nanoTime() / 1000 - got * 1_000_000L / sampleRate
                onPcm(buf, got, channels, sampleRate, pts)
            }
        }, "c4-audio").also { it.start() }
    }

    fun stop() {
        running = false
        try { thread?.join(500) } catch (_: Exception) {}
        try { record.stop() } catch (_: Exception) {}
        record.release()
    }
}

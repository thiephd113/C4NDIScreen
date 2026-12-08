package vn.c4studio.ndiscreen

import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.os.Build
import android.os.Bundle
import android.util.Log
import android.view.Surface
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Màn hình → (GL vẽ vào inputSurface) → H.264 MediaCodec + AAC MediaCodec → FLV → RTMP.
 * Tự kết nối lại khi rớt mạng; mạng nghẽn thì bỏ khung và chờ keyframe.
 */
class RtmpOutput(
    private val server: String,
    private val key: String,
    val width: Int,
    val height: Int,
    private val fps: Int,
    private val bitrateKbps: Int,
    private val audioEnabled: Boolean,
    private val sampleRate: Int,
    private val channels: Int,
) {
    companion object { private const val TAG = "C4RTMP"; private const val MAX_PENDING = 1_500_000L }

    private val stopped = AtomicBoolean(false)
    private val lock = Any()
    @Volatile private var client: RtmpClient? = null
    @Volatile private var live = false
    @Volatile private var startUs = 0L
    private var retryDelayMs = 2000L

    private val video: MediaCodec
    val inputSurface: Surface
    private var audio: MediaCodec? = null

    @Volatile private var avcConfig: ByteArray? = null
    @Volatile private var aacConfig: ByteArray? = null
    @Volatile private var sentAvcHeader = false
    @Volatile private var sentAacHeader = false
    @Volatile private var waitingKeyframe = true

    @Volatile var state: String = "Đang kết nối…"; private set
    @Volatile var kbps = 0; private set
    private var lastBytes = 0L

    init {
        val fmt = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, width, height).apply {
            setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface)
            setInteger(MediaFormat.KEY_BIT_RATE, bitrateKbps * 1000)
            setInteger(MediaFormat.KEY_FRAME_RATE, fps)
            setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 2)
            setInteger(MediaFormat.KEY_BITRATE_MODE, MediaCodecInfo.EncoderCapabilities.BITRATE_MODE_CBR)
            if (Build.VERSION.SDK_INT >= 29) setInteger(MediaFormat.KEY_MAX_B_FRAMES, 0)
        }
        video = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
        try {
            video.configure(fmt, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
        } catch (e: Exception) {
            // Một số máy không nhận CBR: thử lại với chế độ mặc định
            fmt.setInteger(MediaFormat.KEY_BITRATE_MODE, MediaCodecInfo.EncoderCapabilities.BITRATE_MODE_VBR)
            video.reset()
            video.configure(fmt, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
        }
        inputSurface = video.createInputSurface()
        video.start()
        Thread({ drainVideo() }, "rtmp-venc").start()

        if (audioEnabled) {
            val af = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_AAC, sampleRate, channels).apply {
                setInteger(MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC)
                setInteger(MediaFormat.KEY_BIT_RATE, if (channels == 1) 64_000 else 128_000)
                setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 16384)
            }
            audio = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_AAC).also {
                it.configure(af, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
                it.start()
            }
            Thread({ drainAudio() }, "rtmp-aenc").start()
        }
    }

    // ------------------------------------------------------------ Kết nối

    fun start() = connect()

    private fun connect() {
        if (stopped.get()) return
        val target = RtmpTarget.parse(server, key) ?: run { state = "Địa chỉ RTMP không hợp lệ"; return }
        state = "Đang kết nối ${target.host}…"
        val c = RtmpClient(target, object : RtmpClient.Listener {
            override fun onPublishing() {
                retryDelayMs = 2000
                state = "Đang phát"
                synchronized(lock) {
                    sentAvcHeader = false
                    sentAacHeader = false
                    waitingKeyframe = true
                    startUs = System.nanoTime() / 1000
                    live = true
                }
                requestKeyFrame()
                sendMetadata()
            }
            override fun onFailed(message: String) {
                live = false
                client = null
                if (stopped.get()) return
                val delay = retryDelayMs
                retryDelayMs = minOf(retryDelayMs * 2, 30_000)
                state = "$message — thử lại sau ${delay / 1000}s"
                Thread { try { Thread.sleep(delay) } catch (_: Exception) {}; connect() }.start()
            }
        })
        client = c
        c.start()
    }

    fun stop() {
        if (!stopped.compareAndSet(false, true)) return
        live = false
        client?.close()
        client = null
        try { video.stop() } catch (_: Exception) {}
        try { video.release() } catch (_: Exception) {}
        try { inputSurface.release() } catch (_: Exception) {}
        audio?.let { try { it.stop() } catch (_: Exception) {}; try { it.release() } catch (_: Exception) {} }
        audio = null
    }

    /** Gọi mỗi giây để tính bitrate thực tế */
    fun tickStats() {
        val total = client?.totalBytesSent?.get() ?: 0L
        kbps = maxOf(0L, (total - lastBytes) * 8 / 1000).toInt()
        lastBytes = total
    }

    private fun requestKeyFrame() {
        try { video.setParameters(Bundle().apply { putInt(MediaCodec.PARAMETER_KEY_REQUEST_SYNC_FRAME, 0) }) } catch (_: Exception) {}
    }

    private fun tsMs(ptsUs: Long): Long = maxOf(0L, (ptsUs - startUs) / 1000)

    private fun sendMetadata() {
        val props = mutableListOf<Pair<String, Amf>>(
            "width" to Amf.Num(width.toDouble()),
            "height" to Amf.Num(height.toDouble()),
            "videocodecid" to Amf.Num(7.0),
            "videodatarate" to Amf.Num(bitrateKbps.toDouble()),
            "framerate" to Amf.Num(fps.toDouble()),
            "encoder" to Amf.Str("C4 NDI Screen Android"),
        )
        if (audioEnabled) props += listOf(
            "audiocodecid" to Amf.Num(10.0),
            "audiosamplerate" to Amf.Num(sampleRate.toDouble()),
            "audiosamplesize" to Amf.Num(16.0),
            "stereo" to Amf.Bool(channels == 2),
        )
        client?.sendMetadata(props)
    }

    // ------------------------------------------------------------ Video

    private fun drainVideo() {
        val info = MediaCodec.BufferInfo()
        while (!stopped.get()) {
            val idx = try { video.dequeueOutputBuffer(info, 20_000) } catch (e: Exception) { break }
            if (idx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                val f = video.outputFormat
                val sps = f.getByteBuffer("csd-0")?.let { stripStartCode(it) }
                val pps = f.getByteBuffer("csd-1")?.let { stripStartCode(it) }
                if (sps != null && pps != null) avcConfig = buildAvcC(sps, pps)
                continue
            }
            if (idx < 0) continue
            try {
                val buf = video.getOutputBuffer(idx)
                if (buf != null && info.size > 0 && (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) == 0) {
                    buf.position(info.offset); buf.limit(info.offset + info.size)
                    val data = ByteArray(info.size); buf.get(data)
                    handleVideo(data, info.presentationTimeUs, (info.flags and MediaCodec.BUFFER_FLAG_KEY_FRAME) != 0)
                }
            } finally {
                try { video.releaseOutputBuffer(idx, false) } catch (_: Exception) {}
            }
        }
    }

    private fun handleVideo(annexB: ByteArray, ptsUs: Long, key: Boolean) {
        val c = client ?: return
        if (!live || !c.isLive) return
        if (c.pendingBytes.get() > MAX_PENDING) {
            waitingKeyframe = true
            requestKeyFrame()
            return
        }
        if (waitingKeyframe) {
            if (!key) { requestKeyFrame(); return }
            waitingKeyframe = false
        }
        val ts = tsMs(ptsUs)
        if (!sentAvcHeader) {
            val cfg = avcConfig ?: return
            c.sendVideo(byteArrayOf(0x17, 0, 0, 0, 0) + cfg, ts)
            sentAvcHeader = true
        }
        val avcc = annexBToAvcc(annexB)
        if (avcc.isEmpty()) return
        c.sendVideo(byteArrayOf(if (key) 0x17 else 0x27, 1, 0, 0, 0) + avcc, ts)
    }

    // ------------------------------------------------------------ Audio

    /** PCM 16-bit xen kẽ từ AudioCapture */
    fun pushAudio(pcm: ShortArray, frames: Int, ptsUs: Long) {
        val enc = audio ?: return
        if (!live) return
        try {
            val idx = enc.dequeueInputBuffer(10_000)
            if (idx < 0) return
            val buf = enc.getInputBuffer(idx) ?: return
            buf.clear()
            val n = minOf(frames * channels, buf.capacity() / 2)
            buf.asShortBuffer().put(pcm, 0, n)
            enc.queueInputBuffer(idx, 0, n * 2, ptsUs, 0)
        } catch (e: Exception) {
            Log.w(TAG, "audio in: $e")
        }
    }

    private fun drainAudio() {
        val info = MediaCodec.BufferInfo()
        while (!stopped.get()) {
            val enc = audio ?: break
            val idx = try { enc.dequeueOutputBuffer(info, 20_000) } catch (e: Exception) { break }
            if (idx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                enc.outputFormat.getByteBuffer("csd-0")?.let { b -> val a = ByteArray(b.remaining()); b.get(a); aacConfig = a }
                continue
            }
            if (idx < 0) continue
            try {
                val buf = enc.getOutputBuffer(idx)
                if (buf != null && info.size > 0 && (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) == 0) {
                    buf.position(info.offset); buf.limit(info.offset + info.size)
                    val data = ByteArray(info.size); buf.get(data)
                    handleAudio(data, info.presentationTimeUs)
                }
            } finally {
                try { enc.releaseOutputBuffer(idx, false) } catch (_: Exception) {}
            }
        }
    }

    private fun handleAudio(aac: ByteArray, ptsUs: Long) {
        val c = client ?: return
        if (!live || !c.isLive) return
        if (c.pendingBytes.get() > MAX_PENDING * 2) return
        val ts = tsMs(ptsUs)
        if (!sentAacHeader) {
            val cfg = aacConfig ?: return
            c.sendAudio(byteArrayOf(0xAF.toByte(), 0) + cfg, ts)
            sentAacHeader = true
        }
        c.sendAudio(byteArrayOf(0xAF.toByte(), 1) + aac, ts)
    }

    // ------------------------------------------------------------ Tiện ích H.264

    private fun stripStartCode(b: ByteBuffer): ByteArray {
        val a = ByteArray(b.remaining()); b.get(a)
        val skip = when {
            a.size > 4 && a[0].toInt() == 0 && a[1].toInt() == 0 && a[2].toInt() == 0 && a[3].toInt() == 1 -> 4
            a.size > 3 && a[0].toInt() == 0 && a[1].toInt() == 0 && a[2].toInt() == 1 -> 3
            else -> 0
        }
        return a.copyOfRange(skip, a.size)
    }

    private fun buildAvcC(sps: ByteArray, pps: ByteArray): ByteArray {
        val o = ByteArrayOutputStream()
        o.write(1); o.write(sps[1].toInt()); o.write(sps[2].toInt()); o.write(sps[3].toInt())
        o.write(0xFF); o.write(0xE1)
        o.write((sps.size shr 8) and 0xFF); o.write(sps.size and 0xFF); o.write(sps)
        o.write(1)
        o.write((pps.size shr 8) and 0xFF); o.write(pps.size and 0xFF); o.write(pps)
        return o.toByteArray()
    }

    /** Annex-B (00 00 01 / 00 00 00 01) → AVCC (độ dài 4 byte), bỏ SPS/PPS/AUD trong luồng */
    private fun annexBToAvcc(a: ByteArray): ByteArray {
        val starts = ArrayList<IntArray>() // [vị trí NAL, độ dài start code]
        var i = 0
        while (i + 3 <= a.size) {
            if (a[i].toInt() == 0 && a[i + 1].toInt() == 0) {
                if (a[i + 2].toInt() == 1) { starts.add(intArrayOf(i + 3, 3)); i += 3; continue }
                if (i + 4 <= a.size && a[i + 2].toInt() == 0 && a[i + 3].toInt() == 1) { starts.add(intArrayOf(i + 4, 4)); i += 4; continue }
            }
            i++
        }
        if (starts.isEmpty()) {
            // Đã ở dạng AVCC hoặc NAL đơn
            val o = ByteArrayOutputStream()
            o.write((a.size ushr 24) and 0xFF); o.write((a.size ushr 16) and 0xFF); o.write((a.size ushr 8) and 0xFF); o.write(a.size and 0xFF)
            o.write(a); return o.toByteArray()
        }
        val o = ByteArrayOutputStream(a.size + 16)
        for (k in starts.indices) {
            val s = starts[k][0]
            val e = if (k + 1 < starts.size) starts[k + 1][0] - starts[k + 1][1] else a.size
            if (e <= s) continue
            val nalType = a[s].toInt() and 0x1F
            if (nalType == 7 || nalType == 8 || nalType == 9) continue
            val len = e - s
            o.write((len ushr 24) and 0xFF); o.write((len ushr 16) and 0xFF); o.write((len ushr 8) and 0xFF); o.write(len and 0xFF)
            o.write(a, s, len)
        }
        return o.toByteArray()
    }
}

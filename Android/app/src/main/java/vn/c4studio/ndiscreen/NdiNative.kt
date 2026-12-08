package vn.c4studio.ndiscreen

import java.nio.ByteBuffer

/** Hàm native trong libc4ndi.so (src/main/cpp/ndi_jni.cpp) */
object NdiNative {
    init {
        System.loadLibrary("c4ndi")
    }
    external fun create(name: String): Long
    external fun destroy(handle: Long)
    external fun connections(handle: Long): Int
    external fun sendVideo(handle: Long, buffer: ByteBuffer, width: Int, height: Int, stride: Int, fpsN: Int, fpsD: Int)
    external fun sendAudio(handle: Long, planar: FloatArray, samples: Int, channels: Int, sampleRate: Int)
}

/** Bọc một nguồn NDI. Mọi lệnh gửi phải từ cùng luồng loại dữ liệu (video một luồng, audio một luồng). */
class NdiSender private constructor(private var handle: Long) {
    @Volatile private var closed = false
    private var planar = FloatArray(0)

    val connections: Int get() = if (closed) 0 else NdiNative.connections(handle)

    fun sendVideo(buf: ByteBuffer, w: Int, h: Int, stride: Int, fps: Int) {
        if (!closed) NdiNative.sendVideo(handle, buf, w, h, stride, fps * 1000, 1000)
    }

    /** PCM 16-bit xen kẽ → float planar */
    fun sendAudio(pcm: ShortArray, frames: Int, channels: Int, rate: Int) {
        if (closed) return
        if (planar.size < frames * channels) planar = FloatArray(frames * channels)
        for (c in 0 until channels) {
            val off = c * frames
            var i = c
            for (n in 0 until frames) {
                planar[off + n] = pcm[i] / 32768f
                i += channels
            }
        }
        NdiNative.sendAudio(handle, planar, frames, channels, rate)
    }

    fun close() {
        if (closed) return
        closed = true
        NdiNative.destroy(handle)
        handle = 0
    }

    companion object {
        fun create(name: String): NdiSender? {
            val h = NdiNative.create(name)
            return if (h == 0L) null else NdiSender(h)
        }
    }
}

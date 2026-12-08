package vn.c4studio.ndiscreen

import android.graphics.PixelFormat
import android.graphics.SurfaceTexture
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.ImageReader
import android.media.projection.MediaProjection
import android.opengl.EGL14
import android.opengl.EGLConfig
import android.opengl.EGLContext
import android.opengl.EGLDisplay
import android.opengl.EGLExt
import android.opengl.EGLSurface
import android.opengl.GLES11Ext
import android.opengl.GLES20
import android.os.Handler
import android.os.HandlerThread
import android.os.SystemClock
import android.util.Log
import android.view.Surface
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.FloatBuffer

/**
 * MediaProjection → VirtualDisplay → SurfaceTexture (OpenGL) → vẽ đều theo fps tới:
 *  - ImageReader RGBA → NDI (kích thước theo độ phân giải NDI, xoay theo máy)
 *  - Surface của bộ mã hoá H.264 → RTMP (khung cố định, viền đen)
 * Màn hình đứng yên vẫn gửi khung cuối để máy nhận không bị đen.
 */
class GlPipeline(
    private val projection: MediaProjection,
    private val screenW: Int,
    private val screenH: Int,
    private val dpi: Int,
    private val ndiLongEdge: Int,
    private val fps: Int,
    private val ndi: NdiSender?,
    private val rtmp: RtmpOutput?,
) {
    companion object {
        private const val TAG = "C4GL"
        private const val EGL_RECORDABLE_ANDROID = 0x3142

        private const val VS = """
            attribute vec4 aPos;
            attribute vec4 aTex;
            uniform mat4 uTexM;
            varying vec2 vTex;
            void main() { gl_Position = aPos; vTex = (uTexM * aTex).xy; }
        """
        private const val FS = """
            #extension GL_OES_EGL_image_external : require
            precision mediump float;
            varying vec2 vTex;
            uniform samplerExternalOES uTex;
            void main() { gl_FragColor = texture2D(uTex, vTex); }
        """
    }

    private val thread = HandlerThread("c4-gl").apply { start() }
    private val handler = Handler(thread.looper)

    private var eglDisplay: EGLDisplay = EGL14.EGL_NO_DISPLAY
    private var eglContext: EGLContext = EGL14.EGL_NO_CONTEXT
    private var eglConfig: EGLConfig? = null
    private var dummySurface: EGLSurface = EGL14.EGL_NO_SURFACE

    private var oesTex = 0
    private var program = 0
    private var aPos = 0
    private var aTex = 0
    private var uTexM = 0
    private val texM = FloatArray(16)
    private lateinit var quadPos: FloatBuffer
    private lateinit var quadTex: FloatBuffer

    private var surfaceTexture: SurfaceTexture? = null
    private var inputSurface: Surface? = null
    private var virtualDisplay: VirtualDisplay? = null
    @Volatile private var frameAvailable = false
    private var hasFrame = false

    // Kích thước hiện tại của màn hình chụp (đổi khi xoay)
    private var capW = 0
    private var capH = 0

    // Đầu ra NDI
    private var ndiReader: ImageReader? = null
    private var ndiSurface: EGLSurface = EGL14.EGL_NO_SURFACE
    private var ndiW = 0
    private var ndiH = 0

    // Đầu ra RTMP
    private var rtmpSurface: EGLSurface = EGL14.EGL_NO_SURFACE

    @Volatile var sentFrames = 0L; private set
    val outputSize: Pair<Int, Int> get() = ndiW to ndiH

    private val intervalMs = 1000.0 / fps
    private var nextTick = 0L
    @Volatile private var running = false

    fun start() {
        handler.post {
            try {
                setupEgl()
                setupGl()
                setupCapture(screenW, screenH)
                rtmp?.let { rtmpSurface = createWindowSurface(it.inputSurface) }
                running = true
                nextTick = SystemClock.uptimeMillis()
                handler.post(tick)
            } catch (e: Exception) {
                Log.e(TAG, "Khởi tạo GL lỗi", e)
                StreamState.error = "Không khởi tạo được bộ chụp màn hình: ${e.message}"
            }
        }
    }

    /** Gọi khi máy xoay: kích thước màn hình mới */
    fun onScreenSizeChanged(w: Int, h: Int) {
        handler.post {
            if (!running) return@post
            val (cw, ch) = captureSize(w, h)
            if (cw == capW && ch == capH) return@post
            capW = cw; capH = ch
            surfaceTexture?.setDefaultBufferSize(capW, capH)
            virtualDisplay?.resize(capW, capH, dpi)
            setupNdiOutput()
        }
    }

    fun stop() {
        running = false
        val done = Object()
        handler.post {
            try {
                virtualDisplay?.release(); virtualDisplay = null
                releaseNdiOutput()
                if (rtmpSurface != EGL14.EGL_NO_SURFACE) EGL14.eglDestroySurface(eglDisplay, rtmpSurface)
                rtmpSurface = EGL14.EGL_NO_SURFACE
                inputSurface?.release(); surfaceTexture?.release()
                if (eglDisplay != EGL14.EGL_NO_DISPLAY) {
                    EGL14.eglMakeCurrent(eglDisplay, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_CONTEXT)
                    if (dummySurface != EGL14.EGL_NO_SURFACE) EGL14.eglDestroySurface(eglDisplay, dummySurface)
                    EGL14.eglDestroyContext(eglDisplay, eglContext)
                    EGL14.eglTerminate(eglDisplay)
                }
            } catch (e: Exception) {
                Log.w(TAG, "stop: $e")
            }
            synchronized(done) { done.notifyAll() }
        }
        synchronized(done) { try { done.wait(1500) } catch (_: Exception) {} }
        thread.quitSafely()
    }

    // ------------------------------------------------------------ Thiết lập

    /** Kích thước chụp: cạnh dài theo cài đặt NDI (0 = gốc), số chẵn */
    private fun captureSize(w: Int, h: Int): Pair<Int, Int> {
        val long = maxOf(w, h)
        val target = if (ndiLongEdge <= 0) long else minOf(ndiLongEdge, long)
        val s = target.toDouble() / long
        fun even(v: Double) = maxOf(2, (Math.round(v).toInt()) and 1.inv())
        return even(w * s) to even(h * s)
    }

    private fun setupEgl() {
        eglDisplay = EGL14.eglGetDisplay(EGL14.EGL_DEFAULT_DISPLAY)
        val ver = IntArray(2)
        check(EGL14.eglInitialize(eglDisplay, ver, 0, ver, 1)) { "eglInitialize" }
        val attribs = intArrayOf(
            EGL14.EGL_RED_SIZE, 8, EGL14.EGL_GREEN_SIZE, 8, EGL14.EGL_BLUE_SIZE, 8, EGL14.EGL_ALPHA_SIZE, 8,
            EGL14.EGL_RENDERABLE_TYPE, EGL14.EGL_OPENGL_ES2_BIT,
            EGL14.EGL_SURFACE_TYPE, EGL14.EGL_WINDOW_BIT or EGL14.EGL_PBUFFER_BIT,
            EGL_RECORDABLE_ANDROID, 1,
            EGL14.EGL_NONE,
        )
        val configs = arrayOfNulls<EGLConfig>(1)
        val num = IntArray(1)
        check(EGL14.eglChooseConfig(eglDisplay, attribs, 0, configs, 0, 1, num, 0) && num[0] > 0) { "eglChooseConfig" }
        eglConfig = configs[0]
        eglContext = EGL14.eglCreateContext(eglDisplay, eglConfig, EGL14.EGL_NO_CONTEXT,
            intArrayOf(EGL14.EGL_CONTEXT_CLIENT_VERSION, 2, EGL14.EGL_NONE), 0)
        check(eglContext != EGL14.EGL_NO_CONTEXT) { "eglCreateContext" }
        dummySurface = EGL14.eglCreatePbufferSurface(eglDisplay, eglConfig, intArrayOf(EGL14.EGL_WIDTH, 1, EGL14.EGL_HEIGHT, 1, EGL14.EGL_NONE), 0)
        EGL14.eglMakeCurrent(eglDisplay, dummySurface, dummySurface, eglContext)
    }

    private fun createWindowSurface(surface: Surface): EGLSurface =
        EGL14.eglCreateWindowSurface(eglDisplay, eglConfig, surface, intArrayOf(EGL14.EGL_NONE), 0)

    private fun compile(type: Int, src: String): Int {
        val s = GLES20.glCreateShader(type)
        GLES20.glShaderSource(s, src)
        GLES20.glCompileShader(s)
        val ok = IntArray(1)
        GLES20.glGetShaderiv(s, GLES20.GL_COMPILE_STATUS, ok, 0)
        check(ok[0] != 0) { "shader: " + GLES20.glGetShaderInfoLog(s) }
        return s
    }

    private fun setupGl() {
        program = GLES20.glCreateProgram()
        GLES20.glAttachShader(program, compile(GLES20.GL_VERTEX_SHADER, VS))
        GLES20.glAttachShader(program, compile(GLES20.GL_FRAGMENT_SHADER, FS))
        GLES20.glLinkProgram(program)
        aPos = GLES20.glGetAttribLocation(program, "aPos")
        aTex = GLES20.glGetAttribLocation(program, "aTex")
        uTexM = GLES20.glGetUniformLocation(program, "uTexM")

        fun fb(v: FloatArray) = ByteBuffer.allocateDirect(v.size * 4).order(ByteOrder.nativeOrder()).asFloatBuffer().apply { put(v); position(0) }
        quadPos = fb(floatArrayOf(-1f, -1f, 1f, -1f, -1f, 1f, 1f, 1f))
        quadTex = fb(floatArrayOf(0f, 0f, 1f, 0f, 0f, 1f, 1f, 1f))

        val t = IntArray(1)
        GLES20.glGenTextures(1, t, 0)
        oesTex = t[0]
        GLES20.glBindTexture(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, oesTex)
        GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_MIN_FILTER, GLES20.GL_LINEAR)
        GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_MAG_FILTER, GLES20.GL_LINEAR)
        GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_WRAP_S, GLES20.GL_CLAMP_TO_EDGE)
        GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_WRAP_T, GLES20.GL_CLAMP_TO_EDGE)
    }

    private fun setupCapture(w: Int, h: Int) {
        val (cw, ch) = captureSize(w, h)
        capW = cw; capH = ch
        val st = SurfaceTexture(oesTex)
        st.setDefaultBufferSize(capW, capH)
        st.setOnFrameAvailableListener({ frameAvailable = true }, handler)
        surfaceTexture = st
        inputSurface = Surface(st)
        virtualDisplay = projection.createVirtualDisplay(
            "C4NDIScreen", capW, capH, dpi,
            DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR,
            inputSurface, null, handler,
        )
        setupNdiOutput()
    }

    private fun setupNdiOutput() {
        if (ndi == null) { ndiW = capW; ndiH = capH; return }
        releaseNdiOutput()
        ndiW = capW; ndiH = capH
        val reader = ImageReader.newInstance(ndiW, ndiH, PixelFormat.RGBA_8888, 3)
        ndiReader = reader
        ndiSurface = createWindowSurface(reader.surface)
    }

    private fun releaseNdiOutput() {
        if (ndiSurface != EGL14.EGL_NO_SURFACE) {
            EGL14.eglMakeCurrent(eglDisplay, dummySurface, dummySurface, eglContext)
            EGL14.eglDestroySurface(eglDisplay, ndiSurface)
        }
        ndiSurface = EGL14.EGL_NO_SURFACE
        ndiReader?.close()
        ndiReader = null
    }

    // ------------------------------------------------------------ Vẽ theo nhịp

    private val tick = object : Runnable {
        override fun run() {
            if (!running) return
            try { renderFrame() } catch (e: Exception) { Log.w(TAG, "render: $e") }
            nextTick += intervalMs.toLong().coerceAtLeast(1)
            val now = SystemClock.uptimeMillis()
            if (nextTick < now - 200) nextTick = now // tụt quá xa thì bắt nhịp lại
            handler.postAtTime(this, nextTick)
        }
    }

    private fun drawQuad(vx: Int, vy: Int, vw: Int, vh: Int, clearW: Int, clearH: Int) {
        GLES20.glViewport(0, 0, clearW, clearH)
        GLES20.glClearColor(0f, 0f, 0f, 1f)
        GLES20.glClear(GLES20.GL_COLOR_BUFFER_BIT)
        GLES20.glViewport(vx, vy, vw, vh)
        GLES20.glUseProgram(program)
        GLES20.glActiveTexture(GLES20.GL_TEXTURE0)
        GLES20.glBindTexture(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, oesTex)
        GLES20.glUniformMatrix4fv(uTexM, 1, false, texM, 0)
        GLES20.glEnableVertexAttribArray(aPos)
        GLES20.glVertexAttribPointer(aPos, 2, GLES20.GL_FLOAT, false, 0, quadPos)
        GLES20.glEnableVertexAttribArray(aTex)
        GLES20.glVertexAttribPointer(aTex, 2, GLES20.GL_FLOAT, false, 0, quadTex)
        GLES20.glDrawArrays(GLES20.GL_TRIANGLE_STRIP, 0, 4)
    }

    private fun renderFrame() {
        val st = surfaceTexture ?: return
        if (frameAvailable) {
            frameAvailable = false
            EGL14.eglMakeCurrent(eglDisplay, dummySurface, dummySurface, eglContext)
            st.updateTexImage()
            st.getTransformMatrix(texM)
            hasFrame = true
        }
        if (!hasFrame) return
        val nowNs = System.nanoTime()

        // NDI: vẽ đầy khung rồi đọc ảnh RGBA từ ImageReader
        if (ndi != null && ndiSurface != EGL14.EGL_NO_SURFACE) {
            EGL14.eglMakeCurrent(eglDisplay, ndiSurface, ndiSurface, eglContext)
            drawQuad(0, 0, ndiW, ndiH, ndiW, ndiH)
            EGL14.eglSwapBuffers(eglDisplay, ndiSurface)
            ndiReader?.acquireLatestImage()?.let { img ->
                try {
                    val plane = img.planes[0]
                    ndi.sendVideo(plane.buffer, img.width, img.height, plane.rowStride, fps)
                } finally {
                    img.close()
                }
            }
        }

        // RTMP: đặt màn hình vừa vào khung cố định (letterbox)
        if (rtmp != null && rtmpSurface != EGL14.EGL_NO_SURFACE) {
            val cw = rtmp.width; val ch = rtmp.height
            val s = minOf(cw.toDouble() / capW, ch.toDouble() / capH)
            val w = (capW * s).toInt(); val h = (capH * s).toInt()
            EGL14.eglMakeCurrent(eglDisplay, rtmpSurface, rtmpSurface, eglContext)
            drawQuad((cw - w) / 2, (ch - h) / 2, w, h, cw, ch)
            EGLExt.eglPresentationTimeANDROID(eglDisplay, rtmpSurface, nowNs)
            EGL14.eglSwapBuffers(eglDisplay, rtmpSurface)
        }
        sentFrames++
    }
}

package vn.c4studio.ndiscreen

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.content.res.Configuration
import android.hardware.display.DisplayManager
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionManager
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.util.DisplayMetrics
import android.util.Log
import android.view.Display
import android.view.WindowManager

/** Dịch vụ chạy nền: giữ MediaProjection và các đầu ra NDI / RTMP */
class StreamService : Service() {
    companion object {
        const val ACTION_START = "vn.c4studio.ndiscreen.START"
        const val ACTION_STOP = "vn.c4studio.ndiscreen.STOP"
        const val EXTRA_CODE = "code"
        const val EXTRA_DATA = "data"
        private const val CHANNEL = "c4ndi"
        private const val NOTIF_ID = 1
        private const val TAG = "C4Service"
    }

    private var projection: MediaProjection? = null
    private var ndi: NdiSender? = null
    private var rtmp: RtmpOutput? = null
    private var pipeline: GlPipeline? = null
    private var audio: AudioCapture? = null
    private var multicastLock: WifiManager.MulticastLock? = null
    @Suppress("unused") private var nsdManager: Any? = null
    private val main = Handler(Looper.getMainLooper())
    private var lastFrames = 0L
    private var lastW = 0
    private var lastH = 0

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP -> { stopAll(); stopSelf(); return START_NOT_STICKY }
            ACTION_START -> {
                if (projection != null) return START_NOT_STICKY
                startAsForeground()
                val code = intent.getIntExtra(EXTRA_CODE, 0)
                @Suppress("DEPRECATION")
                val data: Intent? = if (Build.VERSION.SDK_INT >= 33) intent.getParcelableExtra(EXTRA_DATA, Intent::class.java)
                                    else intent.getParcelableExtra(EXTRA_DATA)
                if (data == null) { stopSelf(); return START_NOT_STICKY }
                try {
                    begin(code, data)
                } catch (e: Exception) {
                    Log.e(TAG, "begin", e)
                    StreamState.error = "Không bắt đầu được: ${e.message}"
                    stopAll(); stopSelf()
                }
            }
        }
        return START_NOT_STICKY
    }

    private fun startAsForeground() {
        val nm = getSystemService(NotificationManager::class.java)!!
        if (Build.VERSION.SDK_INT >= 26) {
            nm.createNotificationChannel(NotificationChannel(CHANNEL, "Đang phát màn hình", NotificationManager.IMPORTANCE_LOW))
        }
        val stopIntent = PendingIntent.getService(this, 1, Intent(this, StreamService::class.java).setAction(ACTION_STOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        val openIntent = PendingIntent.getActivity(this, 2, Intent(this, MainActivity::class.java),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        val n: Notification = Notification.Builder(this, CHANNEL)
            .setSmallIcon(R.drawable.ic_stat_live)
            .setContentTitle("C4 NDI Screen đang phát")
            .setContentText("Chạm để mở • Dừng ở nút bên dưới")
            .setContentIntent(openIntent)
            .addAction(Notification.Action.Builder(null, "Dừng phát", stopIntent).build())
            .setOngoing(true)
            .build()
        if (Build.VERSION.SDK_INT >= 29) {
            startForeground(NOTIF_ID, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION)
        } else {
            startForeground(NOTIF_ID, n)
        }
    }

    private fun screenSize(): Triple<Int, Int, Int> {
        val wm = getSystemService(WindowManager::class.java)!!
        val dpi = resources.displayMetrics.densityDpi
        return if (Build.VERSION.SDK_INT >= 30) {
            val b = wm.currentWindowMetrics.bounds
            Triple(b.width(), b.height(), dpi)
        } else {
            val m = DisplayMetrics()
            @Suppress("DEPRECATION") wm.defaultDisplay.getRealMetrics(m)
            Triple(m.widthPixels, m.heightPixels, dpi)
        }
    }

    private fun begin(code: Int, data: Intent) {
        StreamState.reset()
        StreamState.error = null
        val s = StreamSettings.load(this)
        val mpm = getSystemService(MediaProjectionManager::class.java)!!
        val proj = mpm.getMediaProjection(code, data) ?: throw IllegalStateException("Không lấy được quyền ghi màn hình")
        projection = proj
        proj.registerCallback(object : MediaProjection.Callback() {
            override fun onStop() { main.post { stopAll(); stopSelf() } }
        }, main)

        if (s.ndiEnabled) {
            // NDI trên Android cần NsdManager hoạt động và khoá multicast Wi‑Fi để máy nhận tìm thấy
            nsdManager = getSystemService(Context.NSD_SERVICE)
            multicastLock = (applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager)
                .createMulticastLock("c4ndi").apply { setReferenceCounted(false); acquire() }
            ndi = NdiSender.create(s.sourceName) ?: throw IllegalStateException("Không khởi tạo được NDI")
        }

        val audioEnabled = s.audio != 0
        if (audioEnabled) {
            audio = try {
                AudioCapture(proj, useMic = s.audio == 2) { pcm, frames, ch, rate, pts ->
                    ndi?.sendAudio(pcm, frames, ch, rate)
                    rtmp?.pushAudio(pcm, frames, pts)
                }
            } catch (e: Exception) {
                Log.w(TAG, "audio", e); StreamState.error = "Không thu được âm thanh: ${e.message}"; null
            }
        }

        if (s.rtmpEnabled) {
            val (cw, ch) = s.canvasSize
            rtmp = RtmpOutput(s.rtmpServer, s.rtmpKey, cw, ch, s.fps, s.rtmpBitrateKbps,
                audioEnabled = audio != null, sampleRate = audio?.sampleRate ?: 48_000, channels = audio?.channels ?: 2)
            rtmp?.start()
        }

        val (w, h, dpi) = screenSize()
        lastW = w; lastH = h
        pipeline = GlPipeline(proj, w, h, dpi, s.resolution, s.fps, ndi, rtmp).also { it.start() }
        audio?.start()

        getSystemService(DisplayManager::class.java)!!.registerDisplayListener(displayListener, main)
        StreamState.live = true
        main.post(statusTick)
    }

    private val displayListener = object : DisplayManager.DisplayListener {
        override fun onDisplayAdded(id: Int) {}
        override fun onDisplayRemoved(id: Int) {}
        override fun onDisplayChanged(id: Int) {
            if (id != Display.DEFAULT_DISPLAY) return
            checkRotation()
        }
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        checkRotation()
    }

    private fun checkRotation() {
        val (w, h, _) = screenSize()
        if (w != lastW || h != lastH) {
            lastW = w; lastH = h
            pipeline?.onScreenSizeChanged(w, h)
        }
    }

    private val statusTick = object : Runnable {
        override fun run() {
            val p = pipeline ?: return
            val frames = p.sentFrames
            StreamState.fps = (frames - lastFrames).toInt()
            lastFrames = frames
            val (w, h) = p.outputSize
            StreamState.width = w; StreamState.height = h
            StreamState.ndiConnections = ndi?.connections ?: 0
            rtmp?.let { it.tickStats(); StreamState.rtmpState = it.state; StreamState.rtmpKbps = it.kbps }
            main.postDelayed(this, 1000)
        }
    }

    private fun stopAll() {
        main.removeCallbacks(statusTick)
        try { getSystemService(DisplayManager::class.java)?.unregisterDisplayListener(displayListener) } catch (_: Exception) {}
        audio?.stop(); audio = null
        pipeline?.stop(); pipeline = null
        rtmp?.stop(); rtmp = null
        ndi?.close(); ndi = null
        try { multicastLock?.release() } catch (_: Exception) {}
        multicastLock = null
        projection?.stop(); projection = null
        StreamState.reset()
        if (Build.VERSION.SDK_INT >= 24) stopForeground(STOP_FOREGROUND_REMOVE) else @Suppress("DEPRECATION") stopForeground(true)
    }

    override fun onDestroy() {
        stopAll()
        super.onDestroy()
    }
}

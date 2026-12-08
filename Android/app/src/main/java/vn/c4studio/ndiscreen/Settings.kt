package vn.c4studio.ndiscreen

import android.content.Context

/** Cài đặt phát, lưu trong SharedPreferences (giống bản iOS). */
data class StreamSettings(
    val ndiEnabled: Boolean,
    val sourceName: String,
    /** Cạnh dài khung NDI: 1280, 1920, hoặc 0 = gốc màn hình */
    val resolution: Int,
    val fps: Int,
    /** 0 = tắt, 1 = âm thanh ứng dụng, 2 = micro */
    val audio: Int,
    val rtmpEnabled: Boolean,
    val rtmpServer: String,
    val rtmpKey: String,
    /** 0 ngang 720p, 1 ngang 1080p, 2 dọc 720p, 3 dọc 1080p */
    val rtmpCanvas: Int,
    val rtmpBitrateKbps: Int,
) {
    val canvasSize: Pair<Int, Int>
        get() = when (rtmpCanvas) {
            1 -> 1920 to 1080
            2 -> 720 to 1280
            3 -> 1080 to 1920
            else -> 1280 to 720
        }

    fun save(ctx: Context) {
        prefs(ctx).edit()
            .putBoolean("ndiEnabled", ndiEnabled)
            .putString("sourceName", sourceName)
            .putInt("resolution", resolution)
            .putInt("fps", fps)
            .putInt("audio", audio)
            .putBoolean("rtmpEnabled", rtmpEnabled)
            .putString("rtmpServer", rtmpServer)
            .putString("rtmpKey", rtmpKey)
            .putInt("rtmpCanvas", rtmpCanvas)
            .putInt("rtmpBitrate", rtmpBitrateKbps)
            .apply()
    }

    companion object {
        const val DEFAULT_NAME = "Android Screen"
        val RESOLUTIONS = listOf(1280 to "720p (cạnh dài 1280)", 1920 to "1080p (cạnh dài 1920)", 0 to "Gốc của màn hình")
        val FPS = listOf(25, 30, 50, 60)
        val AUDIO = listOf("Tắt", "Âm thanh ứng dụng", "Micro")
        val CANVAS = listOf("Ngang 1280×720", "Ngang 1920×1080", "Dọc 720×1280", "Dọc 1080×1920")
        val BITRATES = listOf(1500, 2500, 4000, 6000, 8000)

        private fun prefs(ctx: Context) = ctx.getSharedPreferences("c4ndi", Context.MODE_PRIVATE)

        fun load(ctx: Context): StreamSettings {
            val p = prefs(ctx)
            return StreamSettings(
                ndiEnabled = p.getBoolean("ndiEnabled", true),
                sourceName = p.getString("sourceName", DEFAULT_NAME)?.trim().takeUnless { it.isNullOrEmpty() } ?: DEFAULT_NAME,
                resolution = p.getInt("resolution", 1920),
                fps = p.getInt("fps", 30),
                audio = p.getInt("audio", 1),
                rtmpEnabled = p.getBoolean("rtmpEnabled", false),
                rtmpServer = p.getString("rtmpServer", "") ?: "",
                rtmpKey = p.getString("rtmpKey", "") ?: "",
                rtmpCanvas = p.getInt("rtmpCanvas", 0),
                rtmpBitrateKbps = p.getInt("rtmpBitrate", 4000),
            )
        }
    }
}

/** Trạng thái phát để màn hình chính hiển thị */
object StreamState {
    @Volatile var live = false
    @Volatile var width = 0
    @Volatile var height = 0
    @Volatile var fps = 0
    @Volatile var ndiConnections = 0
    @Volatile var rtmpState: String? = null
    @Volatile var rtmpKbps = 0
    @Volatile var error: String? = null

    fun reset() {
        live = false; width = 0; height = 0; fps = 0; ndiConnections = 0
        rtmpState = null; rtmpKbps = 0
    }
}

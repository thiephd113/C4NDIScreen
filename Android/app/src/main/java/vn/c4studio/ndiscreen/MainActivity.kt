package vn.c4studio.ndiscreen

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.ColorStateList
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.View
import android.widget.AdapterView
import android.widget.ArrayAdapter
import android.widget.Button
import android.widget.Spinner
import android.widget.TextView
import android.widget.Toast
import androidx.activity.result.contract.ActivityResultContracts
import androidx.appcompat.app.AppCompatActivity
import androidx.core.content.ContextCompat
import com.google.android.material.materialswitch.MaterialSwitch
import com.google.android.material.textfield.TextInputEditText

class MainActivity : AppCompatActivity() {

    private lateinit var ndiSwitch: MaterialSwitch
    private lateinit var sourceName: TextInputEditText
    private lateinit var resolution: Spinner
    private lateinit var fps: Spinner
    private lateinit var audio: Spinner
    private lateinit var rtmpSwitch: MaterialSwitch
    private lateinit var rtmpGroup: View
    private lateinit var rtmpServer: TextInputEditText
    private lateinit var rtmpKey: TextInputEditText
    private lateinit var canvas: Spinner
    private lateinit var bitrate: Spinner
    private lateinit var startButton: Button
    private lateinit var statusTitle: TextView
    private lateinit var statusDetail: TextView
    private lateinit var statusDot: View

    private val ui = Handler(Looper.getMainLooper())

    private val projectionLauncher = registerForActivityResult(ActivityResultContracts.StartActivityForResult()) { res ->
        val data = res.data
        if (res.resultCode == RESULT_OK && data != null) {
            val i = Intent(this, StreamService::class.java)
                .setAction(StreamService.ACTION_START)
                .putExtra(StreamService.EXTRA_CODE, res.resultCode)
                .putExtra(StreamService.EXTRA_DATA, data)
            ContextCompat.startForegroundService(this, i)
        } else {
            Toast.makeText(this, "Bạn chưa cho phép ghi màn hình", Toast.LENGTH_SHORT).show()
        }
    }

    private val permissionLauncher = registerForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) {
        requestProjection()
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContentView(R.layout.activity_main)

        ndiSwitch = findViewById<MaterialSwitch>(R.id.ndiSwitch)!!
        sourceName = findViewById<TextInputEditText>(R.id.sourceName)!!
        resolution = findViewById<Spinner>(R.id.resolution)!!
        fps = findViewById<Spinner>(R.id.fps)!!
        audio = findViewById<Spinner>(R.id.audio)!!
        rtmpSwitch = findViewById<MaterialSwitch>(R.id.rtmpSwitch)!!
        rtmpGroup = findViewById<View>(R.id.rtmpGroup)!!
        rtmpServer = findViewById<TextInputEditText>(R.id.rtmpServer)!!
        rtmpKey = findViewById<TextInputEditText>(R.id.rtmpKey)!!
        canvas = findViewById<Spinner>(R.id.canvas)!!
        bitrate = findViewById<Spinner>(R.id.bitrate)!!
        startButton = findViewById<Button>(R.id.startButton)!!
        statusTitle = findViewById<TextView>(R.id.statusTitle)!!
        statusDetail = findViewById<TextView>(R.id.statusDetail)!!
        statusDot = findViewById<View>(R.id.statusDot)!!

        fun Spinner.items(list: List<String>) {
            adapter = ArrayAdapter(this@MainActivity, android.R.layout.simple_spinner_dropdown_item, list)
        }
        resolution.items(StreamSettings.RESOLUTIONS.map { it.second })
        fps.items(StreamSettings.FPS.map { it.toString() })
        audio.items(StreamSettings.AUDIO)
        canvas.items(StreamSettings.CANVAS)
        bitrate.items(StreamSettings.BITRATES.map { "$it kbps" })

        val s = StreamSettings.load(this)
        ndiSwitch.isChecked = s.ndiEnabled
        sourceName.setText(s.sourceName)
        resolution.setSelection(StreamSettings.RESOLUTIONS.indexOfFirst { it.first == s.resolution }.coerceAtLeast(0))
        fps.setSelection(StreamSettings.FPS.indexOf(s.fps).coerceAtLeast(0))
        audio.setSelection(s.audio.coerceIn(0, 2))
        rtmpSwitch.isChecked = s.rtmpEnabled
        rtmpServer.setText(s.rtmpServer)
        rtmpKey.setText(s.rtmpKey)
        canvas.setSelection(s.rtmpCanvas.coerceIn(0, 3))
        bitrate.setSelection(StreamSettings.BITRATES.indexOf(s.rtmpBitrateKbps).coerceAtLeast(0))

        val onChange = { save(); refreshButton() }
        ndiSwitch.setOnCheckedChangeListener { _, _ -> onChange() }
        rtmpSwitch.setOnCheckedChangeListener { _, _ -> onChange() }
        val sel = object : AdapterView.OnItemSelectedListener {
            override fun onItemSelected(p: AdapterView<*>?, v: View?, pos: Int, id: Long) = onChange()
            override fun onNothingSelected(p: AdapterView<*>?) {}
        }
        listOf(resolution, fps, audio, canvas, bitrate).forEach { it.onItemSelectedListener = sel }

        findViewById<Button>(R.id.fillFacebook)!!.setOnClickListener { rtmpServer.setText("rtmps://live-api-s.facebook.com:443/rtmp/"); save() }
        findViewById<Button>(R.id.fillYoutube)!!.setOnClickListener { rtmpServer.setText("rtmp://a.rtmp.youtube.com/live2"); save() }
        findViewById<Button>(R.id.fillCustom)!!.setOnClickListener { rtmpServer.setText("rtmp://IP-SERVER:1935/live"); save() }

        startButton.setOnClickListener {
            save()
            if (StreamState.live) {
                startService(Intent(this, StreamService::class.java).setAction(StreamService.ACTION_STOP))
            } else {
                startStreaming()
            }
        }
        refreshButton()
    }

    override fun onResume() {
        super.onResume()
        ui.post(statusTick)
    }

    override fun onPause() {
        super.onPause()
        save()
        ui.removeCallbacks(statusTick)
    }

    private fun current(): StreamSettings = StreamSettings(
        ndiEnabled = ndiSwitch.isChecked,
        sourceName = sourceName.text?.toString()?.trim().takeUnless { it.isNullOrEmpty() } ?: StreamSettings.DEFAULT_NAME,
        resolution = StreamSettings.RESOLUTIONS[resolution.selectedItemPosition.coerceAtLeast(0)].first,
        fps = StreamSettings.FPS[fps.selectedItemPosition.coerceAtLeast(0)],
        audio = audio.selectedItemPosition.coerceAtLeast(0),
        rtmpEnabled = rtmpSwitch.isChecked,
        rtmpServer = rtmpServer.text?.toString()?.trim() ?: "",
        rtmpKey = rtmpKey.text?.toString()?.trim() ?: "",
        rtmpCanvas = canvas.selectedItemPosition.coerceAtLeast(0),
        rtmpBitrateKbps = StreamSettings.BITRATES[bitrate.selectedItemPosition.coerceAtLeast(0)],
    )

    private fun save() = current().save(this)

    private fun refreshButton() {
        rtmpGroup.visibility = if (rtmpSwitch.isChecked) View.VISIBLE else View.GONE
        if (StreamState.live) {
            startButton.text = "Dừng phát"
            startButton.backgroundTintList = ColorStateList.valueOf(ContextCompat.getColor(this, R.color.live))
        } else {
            startButton.text = when {
                ndiSwitch.isChecked && rtmpSwitch.isChecked -> "Bắt đầu phát NDI + RTMP"
                rtmpSwitch.isChecked -> "Bắt đầu đẩy RTMP"
                else -> "Bắt đầu phát NDI"
            }
            startButton.backgroundTintList = ColorStateList.valueOf(ContextCompat.getColor(this, R.color.accent))
        }
    }

    private fun startStreaming() {
        val s = current()
        if (!s.ndiEnabled && !s.rtmpEnabled) {
            Toast.makeText(this, "Bật ít nhất NDI hoặc RTMP", Toast.LENGTH_SHORT).show(); return
        }
        if (s.rtmpEnabled && RtmpTarget.parse(s.rtmpServer, s.rtmpKey) == null) {
            Toast.makeText(this, "Địa chỉ RTMP chưa đúng: rtmp://server/app hoặc rtmps://…", Toast.LENGTH_LONG).show(); return
        }
        val need = mutableListOf<String>()
        if (s.audio != 0 && checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            need += Manifest.permission.RECORD_AUDIO
        }
        if (Build.VERSION.SDK_INT >= 33 && checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
            need += Manifest.permission.POST_NOTIFICATIONS
        }
        if (need.isNotEmpty()) permissionLauncher.launch(need.toTypedArray()) else requestProjection()
    }

    private fun requestProjection() {
        val mpm = getSystemService(MediaProjectionManager::class.java)!!
        projectionLauncher.launch(mpm.createScreenCaptureIntent())
    }

    private val statusTick = object : Runnable {
        override fun run() {
            val live = StreamState.live
            statusTitle.text = if (live) "ĐANG PHÁT" else "Chưa phát"
            statusDot.background.setTint(ContextCompat.getColor(this@MainActivity, if (live) R.color.live else R.color.idle))
            statusDetail.text = buildString {
                if (live) {
                    append("${StreamState.width}×${StreamState.height} • ${StreamState.fps} fps • ${StreamState.ndiConnections} máy nhận NDI")
                    StreamState.rtmpState?.let {
                        append("\nRTMP: $it")
                        if (StreamState.rtmpKbps > 0) append(" • ${StreamState.rtmpKbps} kbps")
                    }
                }
                StreamState.error?.let { if (isNotEmpty()) append("\n"); append(it) }
            }
            statusDetail.visibility = if (statusDetail.text.isNullOrEmpty()) View.GONE else View.VISIBLE
            refreshButton()
            ui.postDelayed(this, 1000)
        }
    }
}

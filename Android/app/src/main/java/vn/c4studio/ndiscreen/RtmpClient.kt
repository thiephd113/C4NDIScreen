package vn.c4studio.ndiscreen

import java.io.BufferedOutputStream
import java.io.DataInputStream
import java.io.OutputStream
import java.net.InetSocketAddress
import java.net.Socket
import java.net.URI
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong
import javax.net.ssl.SSLSocket
import javax.net.ssl.SSLSocketFactory
import kotlin.random.Random

/** Địa chỉ RTMP: server rtmp(s)://host[:port]/app + stream key (key trống: lấy đoạn cuối của URL). */
class RtmpTarget private constructor(
    val host: String, val port: Int, val tls: Boolean, val app: String, val tcUrl: String, val streamName: String,
) {
    companion object {
        fun parse(server: String, key: String): RtmpTarget? {
            val raw = server.trim()
            var k = key.trim()
            val uri = try { URI(raw) } catch (e: Exception) { return null }
            val scheme = uri.scheme?.lowercase() ?: return null
            if (scheme != "rtmp" && scheme != "rtmps") return null
            val host = uri.host ?: return null
            var path = (uri.rawPath ?: "") + (uri.rawQuery?.let { "?$it" } ?: "")
            path = path.trim('/')
            if (k.isEmpty()) {
                val slash = path.lastIndexOf('/')
                if (slash >= 0) { k = path.substring(slash + 1); path = path.substring(0, slash) }
                else { if (path.isEmpty()) return null; k = path; path = "" }
            }
            val tls = scheme == "rtmps"
            val port = if (uri.port > 0) uri.port else if (tls) 443 else 1935
            val portPart = if (uri.port > 0) ":${uri.port}" else ""
            return RtmpTarget(host, port, tls, path, "$scheme://$host$portPart/$path", k)
        }
    }
}

/**
 * Client RTMP/RTMPS publish tối giản: handshake đơn giản, chunk stream, AMF0.
 * Một luồng đọc (lệnh từ server) + một luồng ghi (hàng đợi gói) để không chặn bộ mã hoá.
 */
class RtmpClient(private val target: RtmpTarget, private val listener: Listener) {
    interface Listener {
        fun onPublishing()
        fun onFailed(message: String)
    }

    private enum class Phase { CONNECTING, CREATING, PUBLISHING, LIVE, CLOSED }

    @Volatile private var phase = Phase.CONNECTING
    private var socket: Socket? = null
    private val queue = LinkedBlockingQueue<ByteArray>()
    val pendingBytes = AtomicLong(0)
    val totalBytesSent = AtomicLong(0)
    private val outChunkSize = 4096
    private var inChunkSize = 128
    private var streamId = 1
    private var bytesIn = 0L
    private var lastAck = 0L
    private var windowAck = 2_500_000L
    private val sendLock = Any()

    val isLive: Boolean get() = phase == Phase.LIVE

    fun start() {
        Thread({ run() }, "rtmp-read").start()
    }

    fun close() {
        if (phase == Phase.CLOSED) return
        if (phase == Phase.LIVE) {
            sendCommand(3, 0, Amf.Str("FCUnpublish"), Amf.Num(0.0), Amf.Null, Amf.Str(target.streamName))
            sendCommand(3, 0, Amf.Str("deleteStream"), Amf.Num(0.0), Amf.Null, Amf.Num(streamId.toDouble()))
        }
        phase = Phase.CLOSED
        queue.offer(ByteArray(0)) // đánh thức luồng ghi
        try { Thread.sleep(150) } catch (_: Exception) {}
        try { socket?.close() } catch (_: Exception) {}
    }

    private fun fail(msg: String) {
        if (phase == Phase.CLOSED) return
        phase = Phase.CLOSED
        queue.offer(ByteArray(0))
        try { socket?.close() } catch (_: Exception) {}
        listener.onFailed(msg)
    }

    // ------------------------------------------------------------ Kết nối + đọc

    private fun run() {
        try {
            val s: Socket = if (target.tls) {
                val raw = Socket()
                raw.connect(InetSocketAddress(target.host, target.port), 10_000)
                (SSLSocketFactory.getDefault() as SSLSocketFactory).createSocket(raw, target.host, target.port, true).also {
                    (it as SSLSocket).startHandshake()
                }
            } else {
                Socket().also { it.connect(InetSocketAddress(target.host, target.port), 10_000) }
            }
            s.tcpNoDelay = true
            s.soTimeout = 0
            socket = s
            val input = DataInputStream(s.getInputStream().buffered(65536))
            val output = BufferedOutputStream(s.getOutputStream(), 65536)

            // Handshake: C0C1 → S0S1 → C2 (= S1) → S2
            val c0c1 = ByteArray(1537)
            c0c1[0] = 3
            Random.nextBytes(c0c1, 9, 1537)
            output.write(c0c1); output.flush()
            val s0s1 = ByteArray(1537); input.readFully(s0s1)
            output.write(s0s1, 1, 1536); output.flush()
            val s2 = ByteArray(1536); input.readFully(s2)

            Thread({ writerLoop(output) }, "rtmp-write").start()

            sendMessage(2, 1, 0, 0, u32(outChunkSize))
            sendCommand(3, 0, Amf.Str("connect"), Amf.Num(1.0), Amf.Obj(listOf(
                "app" to Amf.Str(target.app),
                "type" to Amf.Str("nonprivate"),
                "flashVer" to Amf.Str("FMLE/3.0 (compatible; FMSc/1.0)"),
                "swfUrl" to Amf.Str(target.tcUrl),
                "tcUrl" to Amf.Str(target.tcUrl),
            )))
            readLoop(input)
        } catch (e: Exception) {
            fail("Mất kết nối: ${e.message ?: e.javaClass.simpleName}")
        }
    }

    private class ChunkState { var len = 0; var type = 0; var extended = false; var buf = ByteArray(0); var have = 0 }

    private fun readLoop(input: DataInputStream) {
        val states = HashMap<Int, ChunkState>()
        while (phase != Phase.CLOSED) {
            val b0 = input.readUnsignedByte(); bytesIn++
            val fmt = b0 ushr 6
            var csid = b0 and 0x3F
            if (csid == 0) { csid = 64 + input.readUnsignedByte(); bytesIn++ }
            else if (csid == 1) { csid = 64 + input.readUnsignedByte() + input.readUnsignedByte() * 256; bytesIn += 2 }
            val st = states.getOrPut(csid) { ChunkState() }
            if (fmt <= 2) {
                val ts = read24(input)
                st.extended = ts == 0xFFFFFF
                if (fmt <= 1) {
                    st.len = read24(input)
                    st.type = input.readUnsignedByte()
                    bytesIn += 4
                    if (fmt == 0) { input.readInt(); bytesIn += 4 }
                }
                bytesIn += 3
            }
            if (st.extended) { input.readInt(); bytesIn += 4 }
            if (st.have == 0) st.buf = ByteArray(st.len)
            val n = minOf(inChunkSize, st.len - st.have)
            input.readFully(st.buf, st.have, n)
            bytesIn += n
            st.have += n
            if (st.have >= st.len) {
                val msg = st.buf
                st.have = 0
                handleMessage(st.type, msg)
            }
            if (bytesIn - lastAck >= windowAck / 2) {
                lastAck = bytesIn
                sendMessage(2, 3, 0, 0, u32(bytesIn.toInt()))
            }
        }
    }

    private fun read24(i: DataInputStream): Int =
        (i.readUnsignedByte() shl 16) or (i.readUnsignedByte() shl 8) or i.readUnsignedByte()

    private fun handleMessage(type: Int, p: ByteArray) {
        fun u32At(o: Int): Int = if (p.size < o + 4) 0 else
            ((p[o].toInt() and 0xFF) shl 24) or ((p[o + 1].toInt() and 0xFF) shl 16) or ((p[o + 2].toInt() and 0xFF) shl 8) or (p[o + 3].toInt() and 0xFF)
        when (type) {
            1 -> inChunkSize = maxOf(1, u32At(0) and 0x7FFFFFFF)
            5 -> windowAck = maxOf(1, u32At(0)).toLong()
            4 -> if (p.size >= 6 && p[0].toInt() == 0 && p[1].toInt() == 6) {
                sendMessage(2, 4, 0, 0, byteArrayOf(0, 7, p[2], p[3], p[4], p[5]))
            }
            20, 17 -> handleCommand(Amf0.decodeAll(if (type == 17) p.copyOfRange(1, p.size) else p))
        }
    }

    private fun handleCommand(v: List<Amf>) {
        val name = v.firstOrNull()?.str ?: return
        val txn = v.getOrNull(1)?.num ?: 0.0
        when (name) {
            "_result" -> {
                if (phase == Phase.CONNECTING && txn == 1.0) {
                    sendMessage(2, 5, 0, 0, u32(2_500_000))
                    sendCommand(3, 0, Amf.Str("releaseStream"), Amf.Num(2.0), Amf.Null, Amf.Str(target.streamName))
                    sendCommand(3, 0, Amf.Str("FCPublish"), Amf.Num(3.0), Amf.Null, Amf.Str(target.streamName))
                    sendCommand(3, 0, Amf.Str("createStream"), Amf.Num(4.0), Amf.Null)
                    phase = Phase.CREATING
                } else if (phase == Phase.CREATING && txn == 4.0) {
                    v.getOrNull(3)?.num?.let { streamId = it.toInt() }
                    sendCommand(4, streamId, Amf.Str("publish"), Amf.Num(5.0), Amf.Null, Amf.Str(target.streamName), Amf.Str("live"))
                    phase = Phase.PUBLISHING
                    // Một số server không gửi onStatus: sau 3 giây coi như đã publish
                    Thread {
                        try { Thread.sleep(3000) } catch (_: Exception) {}
                        if (phase == Phase.PUBLISHING) { phase = Phase.LIVE; listener.onPublishing() }
                    }.start()
                }
            }
            "_error" -> {
                val info = v.getOrNull(3)
                fail("Server từ chối: ${info?.prop("description")?.str ?: info?.prop("code")?.str ?: "lỗi không rõ"}")
            }
            "onStatus" -> {
                val info = v.getOrNull(3)
                val code = info?.prop("code")?.str ?: ""
                if (code == "NetStream.Publish.Start") {
                    if (phase != Phase.LIVE) { phase = Phase.LIVE; listener.onPublishing() }
                } else if (listOf("Error", "BadName", "Failed", "Rejected").any { code.contains(it) }) {
                    fail("Server từ chối stream: ${info?.prop("description")?.str ?: code}")
                }
            }
        }
    }

    // ------------------------------------------------------------ Ghi

    private fun writerLoop(out: OutputStream) {
        try {
            while (phase != Phase.CLOSED || queue.isNotEmpty()) {
                val b = queue.poll(500, TimeUnit.MILLISECONDS) ?: continue
                if (b.isEmpty()) { if (phase == Phase.CLOSED) break else continue }
                out.write(b)
                if (queue.isEmpty()) out.flush()
                pendingBytes.addAndGet(-b.size.toLong())
                totalBytesSent.addAndGet(b.size.toLong())
            }
            out.flush()
        } catch (e: Exception) {
            fail("Lỗi gửi: ${e.message ?: e.javaClass.simpleName}")
        }
    }

    private fun u32(v: Int) = byteArrayOf((v ushr 24).toByte(), (v ushr 16).toByte(), (v ushr 8).toByte(), v.toByte())

    /** Đóng gói 1 message thành chunk (fmt 0 + fmt 3) rồi đưa vào hàng đợi ghi */
    private fun sendMessage(csid: Int, type: Int, msid: Int, timestamp: Long, payload: ByteArray) {
        val ext = timestamp >= 0xFFFFFF
        val ts = (timestamp and 0xFFFFFFFFL).toInt()
        val chunks = maxOf(1, (payload.size + outChunkSize - 1) / outChunkSize)
        val out = java.io.ByteArrayOutputStream(payload.size + chunks * 5 + 16)
        var off = 0
        var first = true
        do {
            if (first) {
                out.write(csid and 0x3F)
                val t24 = if (ext) 0xFFFFFF else ts
                out.write((t24 ushr 16) and 0xFF); out.write((t24 ushr 8) and 0xFF); out.write(t24 and 0xFF)
                val l = payload.size
                out.write((l ushr 16) and 0xFF); out.write((l ushr 8) and 0xFF); out.write(l and 0xFF)
                out.write(type)
                out.write(msid and 0xFF); out.write((msid ushr 8) and 0xFF); out.write((msid ushr 16) and 0xFF); out.write((msid ushr 24) and 0xFF)
            } else {
                out.write(0xC0 or (csid and 0x3F))
            }
            if (ext) out.write(u32(ts))
            val n = minOf(outChunkSize, payload.size - off)
            if (n > 0) out.write(payload, off, n)
            off += n
            first = false
        } while (off < payload.size)
        val bytes = out.toByteArray()
        synchronized(sendLock) {
            pendingBytes.addAndGet(bytes.size.toLong())
            queue.offer(bytes)
        }
    }

    private fun sendCommand(csid: Int, msid: Int, vararg values: Amf) =
        sendMessage(csid, 20, msid, 0, Amf0.encode(*values))

    // ------------------------------------------------------------ Media (khi đã live)

    fun sendMetadata(props: List<Pair<String, Amf>>) {
        if (!isLive) return
        sendMessage(5, 18, streamId, 0, Amf0.encode(Amf.Str("@setDataFrame"), Amf.Str("onMetaData"), Amf.Ecma(props)))
    }

    fun sendAudio(payload: ByteArray, tsMs: Long) { if (isLive) sendMessage(4, 8, streamId, tsMs, payload) }
    fun sendVideo(payload: ByteArray, tsMs: Long) { if (isLive) sendMessage(6, 9, streamId, tsMs, payload) }
}

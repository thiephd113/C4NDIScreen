import Foundation
import CoreMedia
import CoreVideo
import VideoToolbox

/// Nối pipeline màn hình → H.264/AAC → FLV → RTMP. Tự kết nối lại khi rớt mạng.
final class RTMPOutput {
    struct Config {
        let server: String
        let key: String
        let width: Int
        let height: Int
        let fps: Double
        let bitrateKbps: Int
        let audio: Bool
    }

    private let config: Config
    private let queue = DispatchQueue(label: "vn.c4studio.rtmp", qos: .userInitiated)
    private var connection: RTMPConnection?
    private var stopped = false
    private var retryDelay: Double = 2

    // Trạng thái dùng chung giữa các queue
    private let lock = NSLock()
    private var _live = false
    private var _forceKey = true
    private var startTime: Double = 0   // host time (giây) khi bắt đầu publish

    // Video
    private let encoder: H264Encoder?
    private var transfer: VTPixelTransferSession?
    private var srcBuffer: CVPixelBuffer?
    private var srcW = 0, srcH = 0
    private var sentAVCHeader = false
    private var waitingKeyframe = true

    // Audio
    private let aac = AACEncoder()
    private var aacConfig: [UInt8]?
    private var sentAACHeader = false

    // Thống kê
    private(set) var state: String = "Đang kết nối…"
    private var lastBytes = 0
    private(set) var kbps = 0
    private(set) var droppedFrames = 0

    /// Bộ đệm gửi tối đa (byte). Vượt quá → bỏ khung, chờ keyframe mới.
    private let maxPending = 1_500_000

    init?(config: Config) {
        guard RTMPConnection.Target(server: config.server, key: config.key) != nil else { return nil }
        self.config = config
        encoder = H264Encoder(width: config.width, height: config.height, fps: config.fps, bitrateKbps: config.bitrateKbps)
        guard encoder != nil else { return nil }

        var t: VTPixelTransferSession?
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &t)
        if let t {
            VTSessionSetProperty(t, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Letterbox)
            VTSessionSetProperty(t, key: kVTPixelTransferPropertyKey_DestinationYCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        }
        transfer = t

        encoder?.onFrame = { [weak self] sample in
            self?.queue.async { self?.handleVideo(sample) }
        }
        aac.onConfig = { [weak self] asc in
            self?.queue.async {
                self?.aacConfig = asc
                self?.sentAACHeader = false
            }
        }
        aac.onPacket = { [weak self] bytes, t in
            self?.queue.async { self?.handleAudio(bytes, time: t) }
        }
    }

    deinit {
        encoder?.invalidate()
        if let t = transfer { VTPixelTransferSessionInvalidate(t) }
    }

    // MARK: - Vòng đời

    func start() {
        queue.async { self.connect() }
    }

    func stop() {
        queue.sync {
            stopped = true
            setLive(false)
            connection?.close()
            connection = nil
        }
    }

    private func connect() {
        guard !stopped, let target = RTMPConnection.Target(server: config.server, key: config.key) else { return }
        state = "Đang kết nối \(target.host)…"
        let c = RTMPConnection(target: target, queue: queue) { [weak self] event in
            self?.handle(event)
        }
        connection = c
        c.start()
    }

    private func handle(_ event: RTMPConnection.Event) {
        switch event {
        case .publishing:
            retryDelay = 2
            state = "Đang phát"
            sentAVCHeader = false
            sentAACHeader = false
            waitingKeyframe = true
            lock.lock()
            startTime = CMClockGetTime(CMClockGetHostTimeClock()).seconds
            _live = true
            _forceKey = true
            lock.unlock()
            sendMetadata()
        case .failed(let msg):
            setLive(false)
            connection = nil
            guard !stopped else { return }
            state = "\(msg) — thử lại sau \(Int(retryDelay))s"
            let delay = retryDelay
            retryDelay = min(retryDelay * 2, 30)
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.connect() }
        }
    }

    private func setLive(_ v: Bool) {
        lock.lock(); _live = v; lock.unlock()
    }

    private var isLive: Bool {
        lock.lock(); defer { lock.unlock() }
        return _live
    }

    private func takeForceKey() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let v = _forceKey; _forceKey = false
        return v
    }

    private func requestKeyFrame() {
        lock.lock(); _forceKey = true; lock.unlock()
    }

    private func timestamp(for seconds: Double) -> UInt32 {
        lock.lock(); let s = startTime; lock.unlock()
        return UInt32(max(0, (seconds - s) * 1000).rounded())
    }

    /// Gọi mỗi giây để tính bitrate thực tế
    func tickStats() {
        queue.async {
            let total = self.connection?.totalBytesSent ?? 0
            self.kbps = max(0, (total - self.lastBytes) * 8 / 1000)
            self.lastBytes = total
        }
    }

    var stats: (state: String, kbps: Int) {
        queue.sync { (state, kbps) }
    }

    // MARK: - Đầu vào video (gọi từ queue video, đồng bộ vì `data` sẽ bị ghi đè)

    func pushVideo(nv12 data: UnsafePointer<UInt8>, width w: Int, height h: Int) {
        guard isLive, let encoder, let transfer else { return }

        if srcBuffer == nil || srcW != w || srcH != h {
            var pb: CVPixelBuffer?
            let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
            CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs as CFDictionary, &pb)
            guard let pb else { return }
            CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
            srcBuffer = pb; srcW = w; srcH = h
        }
        guard let src = srcBuffer else { return }

        // Copy NV12 liền mạch (stride = w) vào CVPixelBuffer
        CVPixelBufferLockBaseAddress(src, [])
        if let y = CVPixelBufferGetBaseAddressOfPlane(src, 0), let uv = CVPixelBufferGetBaseAddressOfPlane(src, 1) {
            let ys = CVPixelBufferGetBytesPerRowOfPlane(src, 0)
            let uvs = CVPixelBufferGetBytesPerRowOfPlane(src, 1)
            for r in 0..<h { memcpy(y + r * ys, data + r * w, w) }
            let uvSrc = data + w * h
            for r in 0..<(h / 2) { memcpy(uv + r * uvs, uvSrc + r * w, w) }
        }
        CVPixelBufferUnlockBaseAddress(src, [])

        var out: CVPixelBuffer?
        if let pool = encoder.pixelBufferPool {
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
        } else {
            let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
            CVPixelBufferCreate(nil, config.width, config.height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs as CFDictionary, &out)
        }
        guard let out else { return }
        // Xoá về đen trước khi letterbox (vùng viền có thể còn hình cũ khi xoay máy)
        Self.fillBlack(out)
        guard VTPixelTransferSessionTransferImage(transfer, from: src, to: out) == noErr else { return }

        let now = CMClockGetTime(CMClockGetHostTimeClock())
        encoder.encode(out, pts: now, forceKeyFrame: takeForceKey())
    }

    private static func fillBlack(_ pb: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        let h = CVPixelBufferGetHeight(pb)
        if let y = CVPixelBufferGetBaseAddressOfPlane(pb, 0) {
            memset(y, 16, CVPixelBufferGetBytesPerRowOfPlane(pb, 0) * h)
        }
        if let uv = CVPixelBufferGetBaseAddressOfPlane(pb, 1) {
            memset(uv, 128, CVPixelBufferGetBytesPerRowOfPlane(pb, 1) * (h / 2))
        }
    }

    // MARK: - Đầu vào audio (gọi từ queue audio)

    func pushAudio(planar: UnsafePointer<Float>, frames: Int, channels: Int, sampleRate: Double, pts: Double) {
        guard config.audio, isLive else { return }
        aac.encode(planar: planar, frames: frames, channels: channels, sampleRate: sampleRate, pts: pts)
    }

    // MARK: - Đóng gói FLV (trên queue RTMP)

    private func sendMetadata() {
        var props: [(String, AMF)] = [
            ("width", .number(Double(config.width))),
            ("height", .number(Double(config.height))),
            ("videocodecid", .number(7)),
            ("videodatarate", .number(Double(config.bitrateKbps))),
            ("framerate", .number(config.fps)),
            ("encoder", .string("C4 NDI Screen")),
        ]
        if config.audio {
            props += [
                ("audiocodecid", .number(10)),
                ("audiodatarate", .number(128)),
                ("audiosamplerate", .number(48000)),
                ("audiosamplesize", .number(16)),
                ("stereo", .bool(true)),
            ]
        }
        connection?.sendMetadata(props)
    }

    private func handleVideo(_ sample: CMSampleBuffer) {
        guard let c = connection, c.isLive else { return }
        let key = H264Encoder.isKeyFrame(sample)

        if c.pendingBytes > maxPending {
            droppedFrames += 1
            waitingKeyframe = true
            requestKeyFrame()
            return
        }
        if waitingKeyframe {
            guard key else { requestKeyFrame(); return }
            waitingKeyframe = false
        }

        let ts = timestamp(for: CMSampleBufferGetPresentationTimeStamp(sample).seconds)
        if !sentAVCHeader, let avcc = H264Encoder.avcC(from: sample) {
            c.sendVideo([0x17, 0x00, 0, 0, 0] + avcc, timestamp: ts)
            sentAVCHeader = true
        }
        guard let nal = H264Encoder.data(of: sample) else { return }
        c.sendVideo([key ? 0x17 : 0x27, 0x01, 0, 0, 0] + nal, timestamp: ts)
    }

    private func handleAudio(_ bytes: [UInt8], time: Double) {
        guard let c = connection, c.isLive else { return }
        if c.pendingBytes > maxPending * 2 { return }
        let ts = timestamp(for: time)
        if !sentAACHeader, let asc = aacConfig {
            c.sendAudio([0xAF, 0x00] + asc, timestamp: ts)
            sentAACHeader = true
        }
        guard sentAACHeader else { return }
        c.sendAudio([0xAF, 0x01] + bytes, timestamp: ts)
    }
}

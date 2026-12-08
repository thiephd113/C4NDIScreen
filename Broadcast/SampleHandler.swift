import ReplayKit

/// Điểm vào của Broadcast Upload Extension.
/// Người dùng bấm "Bắt đầu phát" (trong app hoặc Trung tâm điều khiển) → iOS chạy class này.
class SampleHandler: RPBroadcastSampleHandler {
    private var settings = StreamSettings.load()
    private var sender: NDISender?
    private var rtmp: RTMPOutput?
    private var video: VideoPipeline?
    private var audio: AudioPipeline?
    private let audioQueue = DispatchQueue(label: "vn.c4studio.ndi.audio")
    private var statusTimer: DispatchSourceTimer?
    private var lastFrames = 0

    private func stopWithError(_ msg: String) {
        AppGroup.defaults.set(msg, forKey: StatusKey.lastError)
        finishBroadcastWithError(NSError(domain: "C4NDIScreen", code: 1, userInfo: [NSLocalizedDescriptionKey: msg]))
    }

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        settings = StreamSettings.load()
        AppGroup.defaults.removeObject(forKey: StatusKey.lastError)

        guard settings.ndiEnabled || settings.rtmpEnabled else {
            stopWithError("Chưa bật NDI hay RTMP. Mở app C4 NDI Screen để bật ít nhất một đầu ra.")
            return
        }

        if settings.ndiEnabled {
            guard let s = NDISender(name: settings.sourceName) else {
                stopWithError("Không khởi tạo được NDI. Kiểm tra quyền Mạng cục bộ của app.")
                return
            }
            sender = s
        }

        if settings.rtmpEnabled {
            let size = settings.rtmpCanvas.size
            let fps = Double(settings.frameRate.ratio.n) / Double(settings.frameRate.ratio.d)
            let cfg = RTMPOutput.Config(server: settings.rtmpServer, key: settings.rtmpKey,
                                        width: size.w, height: size.h, fps: fps,
                                        bitrateKbps: settings.rtmpBitrate,
                                        audio: settings.audio != .none)
            guard let out = RTMPOutput(config: cfg) else {
                stopWithError("Địa chỉ RTMP không hợp lệ. Dạng đúng: rtmp://server/app hoặc rtmps://… kèm stream key.")
                return
            }
            rtmp = out
            out.start()
        }

        video = VideoPipeline(sender: sender, rtmp: rtmp, settings: settings)
        audio = settings.audio == .none ? nil : AudioPipeline(sender: sender, rtmp: rtmp)
        startStatus()
    }

    override func broadcastPaused()  { video?.pause() }
    override func broadcastResumed() { video?.resume() }

    override func broadcastFinished() {
        statusTimer?.cancel(); statusTimer = nil
        video?.stop()
        video = nil
        audioQueue.sync { audio = nil }
        rtmp?.stop()
        rtmp = nil
        sender = nil
        let d = AppGroup.defaults
        d.set(false, forKey: StatusKey.isLive)
        d.set(0, forKey: StatusKey.connections)
        d.removeObject(forKey: StatusKey.rtmpState)
        d.set(Date().timeIntervalSince1970, forKey: StatusKey.updatedAt)
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with type: RPSampleBufferType) {
        switch type {
        case .video:
            video?.push(sampleBuffer)
        case .audioApp where settings.audio == .app,
             .audioMic where settings.audio == .mic:
            audioQueue.async { [weak self] in self?.audio?.push(sampleBuffer) }
        default:
            break
        }
    }

    // MARK: - Trạng thái cho app chính hiển thị

    private func startStatus() {
        let t = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in
            guard let self, let video = self.video else { return }
            let frames = video.sentFrames
            let fps = frames - self.lastFrames
            self.lastFrames = frames
            let (w, h) = video.outputSize
            let d = AppGroup.defaults
            d.set(true, forKey: StatusKey.isLive)
            d.set(self.sender?.connections ?? 0, forKey: StatusKey.connections)
            d.set(w, forKey: StatusKey.width)
            d.set(h, forKey: StatusKey.height)
            d.set(fps, forKey: StatusKey.fps)
            if let rtmp = self.rtmp {
                rtmp.tickStats()
                let st = rtmp.stats
                d.set(st.state, forKey: StatusKey.rtmpState)
                d.set(st.kbps, forKey: StatusKey.rtmpKbps)
            } else {
                d.removeObject(forKey: StatusKey.rtmpState)
            }
            d.set(Date().timeIntervalSince1970, forKey: StatusKey.updatedAt)
        }
        t.resume()
        statusTimer = t
    }
}

import Foundation
import CoreMedia
import CoreVideo
import VideoToolbox
import Accelerate
import ReplayKit
import ImageIO

/// Nhận khung hình từ ReplayKit → scale + đổi sang NV12 (BT.709, video range) →
/// xoay theo hướng máy → gửi NDI theo nhịp cố định (lặp lại khung cuối khi màn hình đứng yên).
///
/// Lưu ý: Broadcast Extension bị giới hạn ~50 MB RAM, nên chỉ giữ 1 buffer scale + 1 buffer gửi.
final class VideoPipeline {
    private let sender: NDISender?
    private let rtmp: RTMPOutput?
    private let settings: StreamSettings
    private let queue = DispatchQueue(label: "vn.c4studio.ndi.video", qos: .userInteractive)

    private let lock = NSLock()
    private var busy = false
    private var paused = false

    private var transfer: VTPixelTransferSession?
    private var scaled: CVPixelBuffer?
    private var scaledW = 0, scaledH = 0

    // Khung NV12 liền mạch (Y rồi UV, stride = width) để gửi NDI
    private var frameData: UnsafeMutablePointer<UInt8>?
    private var frameCapacity = 0
    private var frameW = 0, frameH = 0
    private var hasFrame = false

    private var timer: DispatchSourceTimer?

    private(set) var sentFrames: Int = 0   // đọc từ StatusReporter (chấp nhận sai lệch nhỏ)
    var outputSize: (Int, Int) { (frameW, frameH) }

    init(sender: NDISender?, rtmp: RTMPOutput?, settings: StreamSettings) {
        self.sender = sender
        self.rtmp = rtmp
        self.settings = settings
        var t: VTPixelTransferSession?
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &t)
        if let t {
            VTSessionSetProperty(t, key: kVTPixelTransferPropertyKey_DestinationYCbCrMatrix,
                                 value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
            VTSessionSetProperty(t, key: kVTPixelTransferPropertyKey_DestinationColorPrimaries,
                                 value: kCVImageBufferColorPrimaries_ITU_R_709_2)
            VTSessionSetProperty(t, key: kVTPixelTransferPropertyKey_DestinationTransferFunction,
                                 value: kCVImageBufferTransferFunction_ITU_R_709_2)
        }
        transfer = t
    }

    deinit {
        stop()
        if let t = transfer { VTPixelTransferSessionInvalidate(t) }
        frameData?.deallocate()
    }

    // MARK: - Điều khiển

    func pause()  { queue.async { self.paused = true } }
    func resume() { queue.async { self.paused = false } }

    func stop() {
        timer?.cancel()
        timer = nil
    }

    // MARK: - Nhận khung

    func push(_ sampleBuffer: CMSampleBuffer) {
        lock.lock()
        if busy { lock.unlock(); return }   // đang xử lý khung trước → bỏ khung này để giữ RAM thấp
        busy = true
        lock.unlock()

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            setIdle(); return
        }
        var orientation = CGImagePropertyOrientation.up
        if let n = CMGetAttachment(sampleBuffer, key: RPVideoSampleOrientationKey as CFString,
                                   attachmentModeOut: nil) as? NSNumber,
           let o = CGImagePropertyOrientation(rawValue: n.uint32Value) {
            orientation = o
        }

        queue.async {
            self.convert(pixelBuffer, orientation: orientation)
            self.setIdle()
        }
    }

    private func setIdle() {
        lock.lock(); busy = false; lock.unlock()
    }

    // MARK: - Xử lý

    private func even(_ v: Double) -> Int { max(2, Int(v.rounded()) & ~1) }

    private func rotationConstant(for o: CGImagePropertyOrientation) -> Int {
        guard settings.rotation == .auto else { return kRotate0DegreesClockwise }
        var r: Int
        switch o {
        case .right, .rightMirrored: r = kRotate90DegreesClockwise
        case .left, .leftMirrored:   r = kRotate270DegreesClockwise
        case .down, .downMirrored:   r = kRotate180DegreesClockwise
        default:                      r = kRotate0DegreesClockwise
        }
        if settings.flipRotation {
            if r == kRotate90DegreesClockwise { r = kRotate270DegreesClockwise }
            else if r == kRotate270DegreesClockwise { r = kRotate90DegreesClockwise }
        }
        return r
    }

    private func convert(_ src: CVPixelBuffer, orientation: CGImagePropertyOrientation) {
        guard let transfer else { return }
        let srcW = CVPixelBufferGetWidth(src), srcH = CVPixelBufferGetHeight(src)
        let longEdge = Double(max(srcW, srcH))
        let target = settings.resolution == .native ? longEdge : Double(settings.resolution.rawValue)
        let scale = min(1.0, target / longEdge)
        let w = even(Double(srcW) * scale), h = even(Double(srcH) * scale)

        // 1) Scale + đổi màu sang NV12 video range
        if scaled == nil || w != scaledW || h != scaledH {
            scaled = nil
            let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                attrs as CFDictionary, &pb)
            guard let pb else { return }
            CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
            scaled = pb; scaledW = w; scaledH = h
        }
        guard let dst = scaled,
              VTPixelTransferSessionTransferImage(transfer, from: src, to: dst) == noErr
        else { return }

        // 2) Xoay + copy vào bộ đệm NV12 liền mạch
        let rot = rotationConstant(for: orientation)
        let swap = (rot == kRotate90DegreesClockwise || rot == kRotate270DegreesClockwise)
        let outW = swap ? h : w, outH = swap ? w : h
        let needed = outW * outH * 3 / 2
        if needed > frameCapacity {
            frameData?.deallocate()
            frameData = .allocate(capacity: needed)
            frameCapacity = needed
        }
        guard let out = frameData else { return }

        CVPixelBufferLockBaseAddress(dst, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(dst, .readOnly) }
        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(dst, 0),
              let uvBase = CVPixelBufferGetBaseAddressOfPlane(dst, 1) else { return }

        var ySrc = vImage_Buffer(data: yBase, height: vImagePixelCount(h), width: vImagePixelCount(w),
                                 rowBytes: CVPixelBufferGetBytesPerRowOfPlane(dst, 0))
        var yDst = vImage_Buffer(data: out, height: vImagePixelCount(outH), width: vImagePixelCount(outW),
                                 rowBytes: outW)
        vImageRotate90_Planar8(&ySrc, &yDst, UInt8(rot), 0, vImage_Flags(kvImageNoFlags))

        // Mặt phẳng UV xen kẽ (Cb,Cr) = coi mỗi cặp là 1 pixel 16-bit → xoay giữ đúng thứ tự
        var uvSrc = vImage_Buffer(data: uvBase, height: vImagePixelCount(h / 2), width: vImagePixelCount(w / 2),
                                  rowBytes: CVPixelBufferGetBytesPerRowOfPlane(dst, 1))
        var uvDst = vImage_Buffer(data: out + outW * outH, height: vImagePixelCount(outH / 2),
                                  width: vImagePixelCount(outW / 2), rowBytes: outW)
        vImageRotate90_Planar16U(&uvSrc, &uvDst, UInt8(rot), 0x8080, vImage_Flags(kvImageNoFlags))

        frameW = outW; frameH = outH
        hasFrame = true
        if timer == nil { startTimer() }
    }

    // MARK: - Gửi theo nhịp

    private func startTimer() {
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        let ns = Int(settings.frameRate.interval * 1_000_000_000)
        t.schedule(deadline: .now(), repeating: .nanoseconds(ns), leeway: .milliseconds(1))
        t.setEventHandler { [weak self] in self?.sendCurrent() }
        t.resume()
        timer = t
    }

    private func sendCurrent() {
        guard hasFrame, !paused, let data = frameData else { return }
        rtmp?.pushVideo(nv12: data, width: frameW, height: frameH)
        guard let sender else { sentFrames &+= 1; return }
        var f = NDIlib_video_frame_v2_t()
        f.xres = Int32(frameW)
        f.yres = Int32(frameH)
        f.FourCC = NDIlib_FourCC_video_type_NV12
        f.frame_rate_N = settings.frameRate.ratio.n
        f.frame_rate_D = settings.frameRate.ratio.d
        f.picture_aspect_ratio = Float(frameW) / Float(frameH)
        f.frame_format_type = NDIlib_frame_format_type_progressive
        f.timecode = Int64.max              // NDIlib_send_timecode_synthesize
        f.p_data = data
        f.line_stride_in_bytes = Int32(frameW)
        f.p_metadata = nil
        f.timestamp = 0
        sender.send(video: &f)              // gửi đồng bộ: NDI nén xong mới trả về, an toàn bộ nhớ
        sentFrames &+= 1
    }
}

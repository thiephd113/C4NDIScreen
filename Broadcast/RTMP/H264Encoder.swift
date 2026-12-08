import Foundation
import VideoToolbox
import CoreMedia

/// Nén H.264 bằng phần cứng (VideoToolbox). Không dùng B-frame → PTS = DTS, phù hợp RTMP.
final class H264Encoder {
    let width: Int
    let height: Int
    private var session: VTCompressionSession?
    var onFrame: ((CMSampleBuffer) -> Void)?

    init?(width: Int, height: Int, fps: Double, bitrateKbps: Int) {
        self.width = width
        self.height = height
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var s: VTCompressionSession?
        let st = VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height),
            codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
            imageBufferAttributes: attrs as CFDictionary, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        guard st == noErr, let s else { return nil }
        session = s

        let bps = bitrateKbps * 1000
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bps))
        // Trần bitrate 1.5x trong mỗi giây
        let limit = [NSNumber(value: bps * 3 / 2 / 8), NSNumber(value: 1)] as CFArray
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_DataRateLimits, value: limit)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: Int(fps * 2)))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 2))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_TransferFunction, value: kCVImageBufferTransferFunction_ITU_R_709_2)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_YCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        VTCompressionSessionPrepareToEncodeFrames(s)
    }

    deinit { invalidate() }

    func invalidate() {
        if let s = session {
            VTCompressionSessionCompleteFrames(s, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(s)
        }
        session = nil
    }

    var pixelBufferPool: CVPixelBufferPool? {
        guard let s = session else { return nil }
        return VTCompressionSessionGetPixelBufferPool(s)
    }

    func encode(_ pb: CVPixelBuffer, pts: CMTime, forceKeyFrame: Bool) {
        guard let s = session else { return }
        let props: CFDictionary? = forceKeyFrame
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary
            : nil
        VTCompressionSessionEncodeFrame(s, imageBuffer: pb, presentationTimeStamp: pts,
                                        duration: .invalid, frameProperties: props,
                                        infoFlagsOut: nil) { [weak self] status, _, sample in
            guard status == noErr, let sample, let self else { return }
            self.onFrame?(sample)
        }
    }

    // MARK: - Tiện ích FLV

    static func isKeyFrame(_ sample: CMSampleBuffer) -> Bool {
        guard let arr = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]],
              let first = arr.first else { return true }
        return !((first[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false)
    }

    /// AVCDecoderConfigurationRecord (avcC) từ format description
    static func avcC(from sample: CMSampleBuffer) -> [UInt8]? {
        guard let fd = CMSampleBufferGetFormatDescription(sample) else { return nil }
        if let atoms = CMFormatDescriptionGetExtension(fd, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any],
           let avcc = atoms["avcC"] as? Data {
            return [UInt8](avcc)
        }
        // Dự phòng: tự dựng từ SPS/PPS
        var spsPtr: UnsafePointer<UInt8>?, spsLen = 0, ppsPtr: UnsafePointer<UInt8>?, ppsLen = 0, count = 0, nalLen: Int32 = 0
        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, parameterSetIndex: 0, parameterSetPointerOut: &spsPtr, parameterSetSizeOut: &spsLen, parameterSetCountOut: &count, nalUnitHeaderLengthOut: &nalLen) == noErr,
              CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, parameterSetIndex: 1, parameterSetPointerOut: &ppsPtr, parameterSetSizeOut: &ppsLen, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
              let spsPtr, let ppsPtr, spsLen >= 4 else { return nil }
        let sps = Array(UnsafeBufferPointer(start: spsPtr, count: spsLen))
        let pps = Array(UnsafeBufferPointer(start: ppsPtr, count: ppsLen))
        var r: [UInt8] = [1, sps[1], sps[2], sps[3], 0xFF, 0xE1]
        r.appendU16BE(sps.count); r += sps
        r.append(1); r.appendU16BE(pps.count); r += pps
        return r
    }

    /// Dữ liệu NAL dạng AVCC (độ dài 4 byte) — đúng định dạng FLV cần
    static func data(of sample: CMSampleBuffer) -> [UInt8]? {
        guard let bb = CMSampleBufferGetDataBuffer(sample) else { return nil }
        let len = CMBlockBufferGetDataLength(bb)
        var out = [UInt8](repeating: 0, count: len)
        let st = out.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(bb, atOffset: 0, dataLength: len, destination: $0.baseAddress!) }
        return st == noErr ? out : nil
    }
}

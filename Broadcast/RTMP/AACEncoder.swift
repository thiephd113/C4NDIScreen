import Foundation
import AVFoundation

/// PCM float planar → AAC-LC bằng AVAudioConverter.
/// Tự tạo lại converter khi sample rate / số kênh thay đổi (gửi lại AudioSpecificConfig).
final class AACEncoder {
    var onConfig: (([UInt8]) -> Void)?
    /// (gói AAC thô, thời điểm theo giây host-time)
    var onPacket: (([UInt8], Double) -> Void)?

    private var converter: AVAudioConverter?
    private var inFormat: AVAudioFormat?
    private var outFormat: AVAudioFormat?
    private var sampleRate: Double = 0
    private var channels = 0

    private var anchorPTS: Double?
    private var inSamples: Int64 = 0
    private var outSamples: Int64 = 0

    func encode(planar: UnsafePointer<Float>, frames: Int, channels srcChannels: Int, sampleRate sr: Double, pts: Double) {
        let ch = min(srcChannels, 2)
        guard frames > 0, ch > 0, sr > 0 else { return }
        if converter == nil || sr != sampleRate || ch != channels {
            guard setup(sampleRate: sr, channels: ch) else { return }
        }
        guard let converter, let inFormat, let outFormat else { return }

        // Neo thời gian: lệch > 200ms so với dự kiến (âm thanh bị ngắt quãng) thì neo lại
        if let a = anchorPTS {
            let expected = a + Double(inSamples) / sr
            if abs(pts - expected) > 0.2 { anchorPTS = pts; inSamples = 0; outSamples = 0 }
        } else {
            anchorPTS = pts; inSamples = 0; outSamples = 0
        }
        inSamples += Int64(frames)

        guard let pcm = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(frames)),
              let dst = pcm.floatChannelData else { return }
        pcm.frameLength = AVAudioFrameCount(frames)
        for c in 0..<ch {
            dst[c].update(from: planar + c * frames, count: frames)
        }

        var fed = false
        while true {
            let maxPacket = max(converter.maximumOutputPacketSize, 2048)
            let out = AVAudioCompressedBuffer(format: outFormat, packetCapacity: 8, maximumPacketSize: maxPacket)
            var err: NSError?
            let status = converter.convert(to: out, error: &err) { _, inStatus in
                if fed {
                    inStatus.pointee = .noDataNow
                    return nil
                }
                fed = true
                inStatus.pointee = .haveData
                return pcm
            }
            if status == .error || out.packetCount == 0 { break }
            guard let descs = out.packetDescriptions else { break }
            for i in 0..<Int(out.packetCount) {
                let d = descs[i]
                let bytes = [UInt8](UnsafeRawBufferPointer(start: out.data + Int(d.mStartOffset), count: Int(d.mDataByteSize)))
                let t = (anchorPTS ?? pts) + Double(outSamples) / sr
                outSamples += 1024
                onPacket?(bytes, t)
            }
        }
    }

    private func setup(sampleRate sr: Double, channels ch: Int) -> Bool {
        guard let inF = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sr,
                                      channels: AVAudioChannelCount(ch), interleaved: false) else { return false }
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sr, mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: UInt32(MPEG4ObjectID.AAC_LC.rawValue), mBytesPerPacket: 0,
            mFramesPerPacket: 1024, mBytesPerFrame: 0, mChannelsPerFrame: UInt32(ch),
            mBitsPerChannel: 0, mReserved: 0)
        guard let outF = AVAudioFormat(streamDescription: &asbd),
              let conv = AVAudioConverter(from: inF, to: outF) else { return false }
        conv.bitRate = ch == 1 ? 64_000 : 128_000
        converter = conv
        inFormat = inF
        outFormat = outF
        sampleRate = sr
        channels = ch
        anchorPTS = nil
        onConfig?(Self.audioSpecificConfig(sampleRate: sr, channels: ch))
        return true
    }

    /// AudioSpecificConfig 2 byte cho AAC-LC
    static func audioSpecificConfig(sampleRate: Double, channels: Int) -> [UInt8] {
        let rates: [Double] = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]
        let idx = rates.firstIndex(of: sampleRate) ?? 4
        let objectType = 2 // AAC LC
        let v = (objectType << 11) | (idx << 7) | (channels << 3)
        return [UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
    }
}

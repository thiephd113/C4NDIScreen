import Foundation
import CoreMedia
import AudioToolbox

/// Đổi audio ReplayKit (Int16/Int32/Float, interleaved hoặc không, có thể big-endian)
/// sang float planar (FLTP) rồi gửi NDI.
final class AudioPipeline {
    private let sender: NDISender?
    private let rtmp: RTMPOutput?
    private var planar: [Float] = []
    private var ablStorage: UnsafeMutableRawPointer?
    private var ablSize = 0

    init(sender: NDISender?, rtmp: RTMPOutput?) {
        self.sender = sender
        self.rtmp = rtmp
    }

    deinit { ablStorage?.deallocate() }

    func push(_ sampleBuffer: CMSampleBuffer) {
        guard let fmt = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fmt) else { return }
        let asbd = asbdPtr.pointee
        guard asbd.mFormatID == kAudioFormatLinearPCM else { return }

        let frames = CMSampleBufferGetNumSamples(sampleBuffer)
        let channels = Int(asbd.mChannelsPerFrame)
        guard frames > 0, channels > 0 else { return }

        // Lấy AudioBufferList
        var needed = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer, bufferListSizeNeededOut: &needed, bufferListOut: nil, bufferListSize: 0,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: nil)
        guard needed > 0 else { return }
        if needed > ablSize {
            ablStorage?.deallocate()
            ablStorage = .allocate(byteCount: needed, alignment: 16)
            ablSize = needed
        }
        guard let raw = ablStorage else { return }
        let abl = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        var block: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer, bufferListSizeNeededOut: nil, bufferListOut: abl, bufferListSize: needed,
            blockBufferAllocator: kCFAllocatorDefault, blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, blockBufferOut: &block)
        guard status == noErr else { return }
        let buffers = UnsafeMutableAudioBufferListPointer(abl)

        let flags = asbd.mFormatFlags
        let isFloat = flags & kAudioFormatFlagIsFloat != 0
        let bigEndian = flags & kAudioFormatFlagIsBigEndian != 0
        let nonInterleaved = flags & kAudioFormatFlagIsNonInterleaved != 0
        let bytes = Int(asbd.mBitsPerChannel) / 8
        guard bytes == 2 || bytes == 4 else { return }

        if planar.count < frames * channels { planar = [Float](repeating: 0, count: frames * channels) }

        planar.withUnsafeMutableBufferPointer { out in
            for ch in 0..<channels {
                let buf: AudioBuffer
                let index: Int, step: Int
                if nonInterleaved {
                    guard ch < buffers.count else { continue }
                    buf = buffers[ch]; index = 0; step = 1
                } else {
                    buf = buffers[0]; index = ch; step = channels
                }
                guard let base = buf.mData else { continue }
                let maxSamples = Int(buf.mDataByteSize) / bytes
                let dstOffset = ch * frames
                for i in 0..<frames {
                    let s = index + i * step
                    guard s < maxSamples else { out[dstOffset + i] = 0; continue }
                    let off = s * bytes
                    var v: Float
                    if bytes == 2 {
                        var x = base.load(fromByteOffset: off, as: Int16.self)
                        if bigEndian { x = Int16(bigEndian: x) }
                        v = Float(x) / 32768
                    } else if isFloat {
                        var bits = base.load(fromByteOffset: off, as: UInt32.self)
                        if bigEndian { bits = UInt32(bigEndian: bits) }
                        v = Float(bitPattern: bits)
                    } else {
                        var x = base.load(fromByteOffset: off, as: Int32.self)
                        if bigEndian { x = Int32(bigEndian: x) }
                        v = Float(x) / 2_147_483_648
                    }
                    out[dstOffset + i] = v
                }
            }

            let base = UnsafePointer(out.baseAddress!)
            rtmp?.pushAudio(planar: base, frames: frames, channels: channels,
                            sampleRate: asbd.mSampleRate,
                            pts: CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds)
            guard let sender else { return }

            var f = NDIlib_audio_frame_v3_t()
            f.sample_rate = Int32(asbd.mSampleRate)
            f.no_channels = Int32(channels)
            f.no_samples = Int32(frames)
            f.timecode = Int64.max
            f.FourCC = NDIlib_FourCC_audio_type_FLTP
            f.p_data = UnsafeMutableRawPointer(out.baseAddress!).assumingMemoryBound(to: UInt8.self)
            f.channel_stride_in_bytes = Int32(frames * MemoryLayout<Float>.size)
            f.p_metadata = nil
            f.timestamp = 0
            sender.send(audio: &f)
        }
    }
}

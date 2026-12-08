import Foundation

/// Bọc mỏng quanh NDI SDK (C API).
final class NDISender {
    private let instance: OpaquePointer

    init?(name: String) {
        guard NDIlib_initialize() else { return nil }
        var created: OpaquePointer?
        name.withCString { cName in
            var desc = NDIlib_send_create_t()
            desc.p_ndi_name = cName
            desc.p_groups = nil
            desc.clock_video = false   // tự canh nhịp bằng timer
            desc.clock_audio = false
            created = NDIlib_send_create(&desc)
        }
        guard let inst = created else {
            NDIlib_destroy()
            return nil
        }
        instance = inst
    }

    deinit {
        NDIlib_send_destroy(instance)
        NDIlib_destroy()
    }

    /// Số máy nhận đang kết nối (vMix, OBS, Studio Monitor…)
    var connections: Int {
        Int(NDIlib_send_get_no_connections(instance, 0))
    }

    func send(video frame: inout NDIlib_video_frame_v2_t) {
        NDIlib_send_send_video_v2(instance, &frame)
    }

    func send(audio frame: inout NDIlib_audio_frame_v3_t) {
        NDIlib_send_send_audio_v3(instance, &frame)
    }
}

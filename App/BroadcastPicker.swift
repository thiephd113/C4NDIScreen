import SwiftUI
import ReplayKit
import Network

/// Giữ một RPSystemBroadcastPickerView ẩn và "bấm hộ" nút bên trong,
/// để dùng được nút SwiftUI tuỳ biến.
final class BroadcastPicker {
    static let shared = BroadcastPicker()
    let view: RPSystemBroadcastPickerView

    private init() {
        view = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 60, height: 60))
        view.preferredExtension = BroadcastPicker.extensionBundleID()
    }

    func configure(showMic: Bool) {
        view.showsMicrophoneButton = showMic
    }

    func open() {
        for sub in view.subviews {
            if let button = sub as? UIButton {
                button.sendActions(for: .touchUpInside)
                return
            }
        }
    }

    /// Tìm bundle ID thật của extension trong PlugIns (công cụ sideload có thể đã đổi tên).
    static func extensionBundleID() -> String? {
        guard let url = Bundle.main.builtInPlugInsURL,
              let items = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
        else { return nil }
        for item in items where item.pathExtension == "appex" {
            if let b = Bundle(url: item),
               let point = (b.infoDictionary?["NSExtension"] as? [String: Any])?["NSExtensionPointIdentifier"] as? String,
               point == "com.apple.broadcast-services-upload" {
                return b.bundleIdentifier
            }
        }
        return nil
    }
}

struct BroadcastPickerHost: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let host = UIView()
        host.addSubview(BroadcastPicker.shared.view)
        host.alpha = 0.02
        host.isUserInteractionEnabled = false
        return host
    }
    func updateUIView(_ uiView: UIView, context: Context) {}
}

/// Duyệt dịch vụ _ndi._tcp một lần để iOS hiện hộp thoại xin quyền "Mạng cục bộ".
/// Extension dùng chung quyền này với app chính.
final class LocalNetworkPermission {
    static let shared = LocalNetworkPermission()
    private var browser: NWBrowser?

    func trigger() {
        guard browser == nil else { return }
        let b = NWBrowser(for: .bonjour(type: "_ndi._tcp", domain: nil), using: .tcp)
        b.stateUpdateHandler = { _ in }
        b.start(queue: .main)
        browser = b
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            self?.browser?.cancel()
            self?.browser = nil
        }
    }
}

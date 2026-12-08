import SwiftUI

struct ContentView: View {
    @AppStorage(SettingKey.sourceName, store: AppGroup.defaults) private var sourceName = StreamSettings.defaultName
    @AppStorage(SettingKey.resolution, store: AppGroup.defaults) private var resolution = OutputResolution.fhd1080.rawValue
    @AppStorage(SettingKey.frameRate, store: AppGroup.defaults) private var frameRate = FrameRate.fps30.rawValue
    @AppStorage(SettingKey.audio, store: AppGroup.defaults) private var audio = AudioSource.app.rawValue
    @AppStorage(SettingKey.rotation, store: AppGroup.defaults) private var rotation = RotationMode.auto.rawValue
    @AppStorage(SettingKey.flipRotation, store: AppGroup.defaults) private var flipRotation = false
    @AppStorage(SettingKey.ndiEnabled, store: AppGroup.defaults) private var ndiEnabled = true
    @AppStorage(SettingKey.rtmpEnabled, store: AppGroup.defaults) private var rtmpEnabled = false
    @AppStorage(SettingKey.rtmpServer, store: AppGroup.defaults) private var rtmpServer = ""
    @AppStorage(SettingKey.rtmpKey, store: AppGroup.defaults) private var rtmpKey = ""
    @AppStorage(SettingKey.rtmpCanvas, store: AppGroup.defaults) private var rtmpCanvas = RTMPCanvas.landscape720.rawValue
    @AppStorage(SettingKey.rtmpBitrate, store: AppGroup.defaults) private var rtmpBitrate = 4000

    @State private var status = LiveStatus()
    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    statusCard
                    Button(action: startStop) {
                        Label(status.isLive ? "Dừng phát" : startTitle,
                              systemImage: status.isLive ? "stop.circle.fill" : "dot.radiowaves.left.and.right")
                            .font(.headline)
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(status.isLive ? .red : .accentColor)
                    .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
                } footer: {
                    Text("Cũng có thể bật từ Trung tâm điều khiển: giữ nút Ghi màn hình → chọn C4 NDI Screen.")
                }

                Section {
                    Toggle("Phát NDI", isOn: $ndiEnabled)
                    TextField("Tên nguồn", text: $sourceName)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Picker("Độ phân giải", selection: $resolution) {
                        ForEach(OutputResolution.allCases) { Text($0.label).tag($0.rawValue) }
                    }
                    Picker("Khung hình/giây", selection: $frameRate) {
                        ForEach(FrameRate.allCases) { Text($0.label).tag($0.rawValue) }
                    }
                    Picker("Âm thanh", selection: $audio) {
                        ForEach(AudioSource.allCases) { Text($0.label).tag($0.rawValue) }
                    }
                } header: {
                    Text("NDI & chung")
                } footer: {
                    Text("Độ phân giải áp dụng cho NDI; fps và âm thanh dùng chung cho NDI và RTMP.")
                }

                Section {
                    Toggle("Đẩy RTMP", isOn: $rtmpEnabled)
                    if rtmpEnabled {
                        TextField("rtmp://server/app hoặc rtmps://…", text: $rtmpServer)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        SecureField("Stream key", text: $rtmpKey)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Menu("Điền nhanh server") {
                            Button("Facebook Live") { rtmpServer = "rtmps://live-api-s.facebook.com:443/rtmp/" }
                            Button("YouTube") { rtmpServer = "rtmp://a.rtmp.youtube.com/live2" }
                            Button("Server riêng (MediaMTX)") { rtmpServer = "rtmp://IP-SERVER:1935/live" }
                        }
                        Picker("Khung hình", selection: $rtmpCanvas) {
                            ForEach(RTMPCanvas.allCases) { Text($0.label).tag($0.rawValue) }
                        }
                        Picker("Bitrate", selection: $rtmpBitrate) {
                            ForEach(StreamSettings.bitrateOptions, id: \.self) { Text("\($0) kbps").tag($0) }
                        }
                    }
                } header: {
                    Text("RTMP (Facebook / YouTube / server riêng)")
                } footer: {
                    Text("Màn hình được đặt vừa vào khung đã chọn, phần thừa là viền đen. Livestream bán hàng dạng dọc thì chọn khung Dọc. Bật cả NDI lẫn RTMP thì nên để NDI ở 720p cho nhẹ máy.")
                }

                Section {
                    Picker("Hướng hình", selection: $rotation) {
                        ForEach(RotationMode.allCases) { Text($0.label).tag($0.rawValue) }
                    }
                    Toggle("Đảo chiều xoay ngang", isOn: $flipRotation)
                } header: {
                    Text("Xoay")
                } footer: {
                    Text("Nếu xoay ngang mà hình trên vMix bị lộn ngược, bật “Đảo chiều xoay ngang”.")
                }

                Section("Lưu ý") {
                    Text("• Cài đặt áp dụng từ lần bấm phát tiếp theo.")
                    Text("• Full NDI 1080p30 cần khoảng 100–130 Mbps: dùng Wi‑Fi 5 GHz/6 GHz gần router, hoặc cáp LAN.")
                    Text("• Màn hình đứng yên vẫn gửi đều khung cuối để máy nhận không bị đen.")
                    if !AppGroup.isAvailable {
                        Text("• App Group chưa hoạt động: extension sẽ dùng cài đặt mặc định (iPhone Screen, 1080p30, âm thanh app).")
                            .foregroundStyle(.orange)
                    }
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
            .navigationTitle("C4 NDI Screen")
            .background(BroadcastPickerHost().frame(width: 1, height: 1))
        }
        .onReceive(tick) { _ in status = LiveStatus.read() }
        .onAppear { status = LiveStatus.read() }
    }

    private var statusCard: some View {
        HStack(spacing: 12) {
            Circle()
                .fill(status.isLive ? Color.red : Color.gray.opacity(0.4))
                .frame(width: 14, height: 14)
            VStack(alignment: .leading, spacing: 2) {
                Text(status.isLive ? "ĐANG PHÁT" : "Chưa phát").font(.headline)
                if status.isLive {
                    Text("\(status.width)×\(status.height) • \(status.fps) fps • \(status.connections) máy nhận")
                        .font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
                } else if let err = status.error {
                    Text(err).font(.subheadline).foregroundStyle(.red)
                }
            }
            Spacer()
        }
        .padding(.vertical, 4)
    }

    private var startTitle: String {
        switch (ndiEnabled, rtmpEnabled) {
        case (true, true): return "Bắt đầu phát NDI + RTMP"
        case (false, true): return "Bắt đầu đẩy RTMP"
        default: return "Bắt đầu phát NDI"
        }
    }

    private func startStop() {
        BroadcastPicker.shared.configure(showMic: audio == AudioSource.mic.rawValue)
        BroadcastPicker.shared.open()
    }
}

struct LiveStatus {
    var isLive = false
    var connections = 0
    var width = 0
    var height = 0
    var fps = 0
    var error: String?
    var rtmpState: String?
    var rtmpKbps = 0

    static func read() -> LiveStatus {
        let d = AppGroup.defaults
        let updated = d.double(forKey: StatusKey.updatedAt)
        // Extension cập nhật mỗi giây; quá 4 giây không cập nhật coi như đã dừng
        let fresh = Date().timeIntervalSince1970 - updated < 4
        return LiveStatus(
            isLive: d.bool(forKey: StatusKey.isLive) && fresh,
            connections: d.integer(forKey: StatusKey.connections),
            width: d.integer(forKey: StatusKey.width),
            height: d.integer(forKey: StatusKey.height),
            fps: d.integer(forKey: StatusKey.fps),
            error: d.string(forKey: StatusKey.lastError),
            rtmpState: fresh ? d.string(forKey: StatusKey.rtmpState) : nil,
            rtmpKbps: d.integer(forKey: StatusKey.rtmpKbps)
        )
    }
}

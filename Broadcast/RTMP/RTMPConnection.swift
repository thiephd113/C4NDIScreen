import Foundation
import Network

/// Client RTMP/RTMPS publish tối giản (handshake đơn giản, chunk stream, AMF0).
/// Mọi hàm public phải gọi trên `queue`.
final class RTMPConnection {
    enum Event {
        case publishing
        case failed(String)
    }

    struct Target {
        let host: String
        let port: UInt16
        let tls: Bool
        let app: String
        let tcUrl: String
        let streamName: String

        /// server: rtmp(s)://host[:port]/app ; key: stream key.
        /// Nếu key trống thì lấy phần cuối của URL làm stream name (vd rtmp://ip/live/cam1).
        init?(server: String, key: String) {
            let raw = server.trimmingCharacters(in: .whitespacesAndNewlines)
            var k = key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let comps = URLComponents(string: raw),
                  let scheme = comps.scheme?.lowercased(), scheme == "rtmp" || scheme == "rtmps",
                  let host = comps.host, !host.isEmpty else { return nil }
            var path = comps.percentEncodedPath
            if let q = comps.percentEncodedQuery { path += "?" + q }
            path = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if k.isEmpty {
                if let slash = path.lastIndex(of: "/") {
                    k = String(path[path.index(after: slash)...])
                    path = String(path[..<slash])
                } else {
                    // rtmp://host/stream (vd MediaMTX): app rỗng, stream = path
                    guard !path.isEmpty else { return nil }
                    k = path
                    path = ""
                }
            }
            self.init(host: host, port: comps.port, tls: scheme == "rtmps", app: path, key: k)
        }

        private init(host: String, port: Int?, tls: Bool, app: String, key: String) {
            self.host = host
            self.port = UInt16(port ?? (tls ? 443 : 1935))
            self.tls = tls
            self.app = app
            let portPart = port.map { ":\($0)" } ?? ""
            self.tcUrl = "\(tls ? "rtmps" : "rtmp")://\(host)\(portPart)/\(app)"
            self.streamName = key
        }
    }

    private enum Phase { case handshake, connecting, creatingStream, publishing, live, closed }

    let queue: DispatchQueue
    private let target: Target
    private let onEvent: (Event) -> Void
    private var conn: NWConnection?
    private var phase: Phase = .handshake

    private var inBuf: [UInt8] = []
    private var c2Sent = false
    private var outChunkSize = 4096
    private var inChunkSize = 128
    private var streamId: UInt32 = 1
    private var windowAck: Int = 2_500_000
    private var bytesIn = 0
    private var lastAck = 0

    private struct ChunkState {
        var len = 0
        var type: UInt8 = 0
        var msid: UInt32 = 0
        var extended = false
        var buf: [UInt8] = []
    }
    private var chunkStates: [Int: ChunkState] = [:]

    /// Số byte đã đưa cho socket nhưng chưa gửi xong — dùng để chống nghẽn
    private(set) var pendingBytes = 0
    private(set) var totalBytesSent: Int = 0

    init(target: Target, queue: DispatchQueue, onEvent: @escaping (Event) -> Void) {
        self.target = target
        self.queue = queue
        self.onEvent = onEvent
    }

    // MARK: - Kết nối

    func start() {
        let params: NWParameters
        if target.tls {
            params = NWParameters(tls: NWProtocolTLS.Options(), tcp: NWProtocolTCP.Options())
        } else {
            params = .tcp
        }
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
        }
        let c = NWConnection(host: NWEndpoint.Host(target.host),
                             port: NWEndpoint.Port(rawValue: target.port) ?? 1935,
                             using: params)
        conn = c
        c.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.sendHandshake()
                self.receive()
            case .failed(let e):
                self.fail("Mất kết nối: \(e.localizedDescription)")
            case .waiting(let e):
                self.fail("Không kết nối được server: \(e.localizedDescription)")
            default: break
            }
        }
        c.start(queue: queue)
    }

    func close() {
        guard phase != .closed else { return }
        if phase == .live {
            sendCommand(csid: 3, msid: 0, [.string("FCUnpublish"), .number(0), .null, .string(target.streamName)])
            sendCommand(csid: 3, msid: 0, [.string("deleteStream"), .number(0), .null, .number(Double(streamId))])
        }
        phase = .closed
        conn?.cancel()
        conn = nil
    }

    private func fail(_ msg: String) {
        guard phase != .closed else { return }
        phase = .closed
        conn?.cancel()
        conn = nil
        onEvent(.failed(msg))
    }

    // MARK: - Gửi thô

    private func write(_ bytes: [UInt8]) {
        guard let conn, !bytes.isEmpty else { return }
        let n = bytes.count
        pendingBytes += n
        conn.send(content: Data(bytes), completion: .contentProcessed { [weak self] err in
            guard let self else { return }
            self.queue.async {
                self.pendingBytes -= n
                self.totalBytesSent += n
                if let err { self.fail("Lỗi gửi: \(err.localizedDescription)") }
            }
        })
    }

    private func sendHandshake() {
        var c0c1: [UInt8] = [0x03]
        c0c1.appendU32BE(0)                // time
        c0c1.appendU32BE(0)                // zero
        for _ in 0..<1528 { c0c1.append(UInt8.random(in: 0...255)) }
        write(c0c1)
    }

    /// Đóng gói 1 message thành các chunk (fmt 0 + fmt 3)
    private func sendMessage(csid: UInt8, type: UInt8, msid: UInt32, timestamp: UInt32, payload: [UInt8]) {
        var out: [UInt8] = []
        out.reserveCapacity(payload.count + payload.count / outChunkSize * 5 + 16)
        let ext = timestamp >= 0xFFFFFF
        var offset = 0
        var first = true
        repeat {
            if first {
                out.append(csid & 0x3F)
                out.appendU24BE(ext ? 0xFFFFFF : Int(timestamp))
                out.appendU24BE(payload.count)
                out.append(type)
                out.appendU32LE(msid)
            } else {
                out.append(0xC0 | (csid & 0x3F))
            }
            if ext { out.appendU32BE(timestamp) }
            let n = Swift.min(outChunkSize, payload.count - offset)
            if n > 0 { out.append(contentsOf: payload[offset..<offset + n]) }
            offset += n
            first = false
        } while offset < payload.count
        write(out)
    }

    private func sendCommand(csid: UInt8, msid: UInt32, _ values: [AMF]) {
        sendMessage(csid: csid, type: 20, msid: msid, timestamp: 0, payload: AMF0Encoder.encode(values))
    }

    // MARK: - Media (gọi khi đã live)

    var isLive: Bool { phase == .live }

    func sendMetadata(_ props: [(String, AMF)]) {
        guard phase == .live else { return }
        let payload = AMF0Encoder.encode([.string("@setDataFrame"), .string("onMetaData"), .ecmaArray(props)])
        sendMessage(csid: 5, type: 18, msid: streamId, timestamp: 0, payload: payload)
    }

    func sendAudio(_ payload: [UInt8], timestamp: UInt32) {
        guard phase == .live else { return }
        sendMessage(csid: 4, type: 8, msid: streamId, timestamp: timestamp, payload: payload)
    }

    func sendVideo(_ payload: [UInt8], timestamp: UInt32) {
        guard phase == .live else { return }
        sendMessage(csid: 6, type: 9, msid: streamId, timestamp: timestamp, payload: payload)
    }

    // MARK: - Nhận

    private func receive() {
        conn?.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, err in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.bytesIn += data.count
                self.inBuf.append(contentsOf: data)
                self.process()
                self.maybeAck()
            }
            if let err { self.fail("Mất kết nối: \(err.localizedDescription)"); return }
            if done { self.fail("Server đã đóng kết nối"); return }
            if self.phase != .closed { self.receive() }
        }
    }

    private func maybeAck() {
        guard phase != .handshake, bytesIn - lastAck >= windowAck / 2 else { return }
        lastAck = bytesIn
        var p: [UInt8] = []; p.appendU32BE(UInt32(truncatingIfNeeded: bytesIn))
        sendMessage(csid: 2, type: 3, msid: 0, timestamp: 0, payload: p)
    }

    private func process() {
        if phase == .handshake {
            if !c2Sent && inBuf.count >= 1 + 1536 {
                write(Array(inBuf[1..<1537]))   // C2 = S1
                c2Sent = true
            }
            guard inBuf.count >= 1 + 1536 + 1536 else { return }
            inBuf.removeFirst(1 + 1536 + 1536)
            phase = .connecting
            afterHandshake()
        }
        parseChunks()
    }

    private func afterHandshake() {
        var cs: [UInt8] = []; cs.appendU32BE(UInt32(outChunkSize))
        sendMessage(csid: 2, type: 1, msid: 0, timestamp: 0, payload: cs)
        sendCommand(csid: 3, msid: 0, [
            .string("connect"), .number(1),
            .object([
                ("app", .string(target.app)),
                ("type", .string("nonprivate")),
                ("flashVer", .string("FMLE/3.0 (compatible; FMSc/1.0)")),
                ("swfUrl", .string(target.tcUrl)),
                ("tcUrl", .string(target.tcUrl)),
            ]),
        ])
    }

    private func parseChunks() {
        while phase != .closed {
            guard !inBuf.isEmpty else { return }
            let b0 = inBuf[0]
            let fmt = Int(b0 >> 6)
            var csid = Int(b0 & 0x3F)
            var hdr = 1
            if csid == 0 {
                guard inBuf.count >= 2 else { return }
                csid = 64 + Int(inBuf[1]); hdr = 2
            } else if csid == 1 {
                guard inBuf.count >= 3 else { return }
                csid = 64 + Int(inBuf[1]) + Int(inBuf[2]) * 256; hdr = 3
            }
            let mhLen = [11, 7, 3, 0][fmt]
            guard inBuf.count >= hdr + mhLen else { return }
            var st = chunkStates[csid] ?? ChunkState()
            var p = hdr
            if fmt <= 2 {
                let ts = Int(inBuf[p]) << 16 | Int(inBuf[p + 1]) << 8 | Int(inBuf[p + 2])
                st.extended = ts == 0xFFFFFF
                p += 3
                if fmt <= 1 {
                    st.len = Int(inBuf[p]) << 16 | Int(inBuf[p + 1]) << 8 | Int(inBuf[p + 2])
                    st.type = inBuf[p + 3]
                    p += 4
                    if fmt == 0 {
                        st.msid = UInt32(inBuf[p]) | UInt32(inBuf[p + 1]) << 8 | UInt32(inBuf[p + 2]) << 16 | UInt32(inBuf[p + 3]) << 24
                        p += 4
                    }
                }
            }
            if st.extended { p += 4 }
            let remaining = st.len - st.buf.count
            let n = Swift.min(inChunkSize, remaining)
            guard inBuf.count >= p + n else { return }
            st.buf.append(contentsOf: inBuf[p..<p + n])
            inBuf.removeFirst(p + n)
            if st.buf.count >= st.len {
                let msg = st.buf
                st.buf = []
                chunkStates[csid] = st
                handleMessage(type: st.type, payload: msg)
            } else {
                chunkStates[csid] = st
            }
        }
    }

    private func handleMessage(type: UInt8, payload: [UInt8]) {
        func u32(_ o: Int) -> Int {
            guard payload.count >= o + 4 else { return 0 }
            return Int(payload[o]) << 24 | Int(payload[o + 1]) << 16 | Int(payload[o + 2]) << 8 | Int(payload[o + 3])
        }
        switch type {
        case 1: inChunkSize = max(1, u32(0) & 0x7FFF_FFFF)
        case 5: windowAck = max(1, u32(0))
        case 4:
            // User control: Ping request (6) → Pong (7)
            if payload.count >= 6, payload[0] == 0, payload[1] == 6 {
                var pong: [UInt8] = [0, 7]
                pong.append(contentsOf: payload[2..<6])
                sendMessage(csid: 2, type: 4, msid: 0, timestamp: 0, payload: pong)
            }
        case 20, 17:
            let body = type == 17 ? Array(payload.dropFirst()) : payload
            handleCommand(AMF0Decoder.decodeAll(body))
        default: break
        }
    }

    private func handleCommand(_ v: [AMF]) {
        guard let name = v.first?.stringValue else { return }
        let txn = v.count > 1 ? (v[1].numberValue ?? 0) : 0
        switch name {
        case "_result":
            if phase == .connecting && txn == 1 {
                var w: [UInt8] = []; w.appendU32BE(2_500_000)
                sendMessage(csid: 2, type: 5, msid: 0, timestamp: 0, payload: w)
                sendCommand(csid: 3, msid: 0, [.string("releaseStream"), .number(2), .null, .string(target.streamName)])
                sendCommand(csid: 3, msid: 0, [.string("FCPublish"), .number(3), .null, .string(target.streamName)])
                sendCommand(csid: 3, msid: 0, [.string("createStream"), .number(4), .null])
                phase = .creatingStream
            } else if phase == .creatingStream && txn == 4 {
                if v.count > 3, let id = v[3].numberValue { streamId = UInt32(id) }
                sendCommand(csid: 4, msid: streamId, [.string("publish"), .number(5), .null,
                                                       .string(target.streamName), .string("live")])
                phase = .publishing
                // Một số server không gửi onStatus: sau 3 giây coi như đã publish
                queue.asyncAfter(deadline: .now() + 3) { [weak self] in
                    guard let self, self.phase == .publishing else { return }
                    self.phase = .live
                    self.onEvent(.publishing)
                }
            }
        case "_error":
            let desc = v.count > 3 ? (v[3].property("description")?.stringValue ?? v[3].property("code")?.stringValue) : nil
            fail("Server từ chối: \(desc ?? "lỗi không rõ")")
        case "onStatus":
            let info = v.count > 3 ? v[3] : .null
            let code = info.property("code")?.stringValue ?? ""
            if code == "NetStream.Publish.Start" {
                phase = .live
                onEvent(.publishing)
            } else if code.contains("Error") || code.contains("BadName") || code.contains("Failed") || code.contains("Rejected") {
                fail("Server từ chối stream: \(info.property("description")?.stringValue ?? code)")
            }
        default:
            break
        }
    }
}

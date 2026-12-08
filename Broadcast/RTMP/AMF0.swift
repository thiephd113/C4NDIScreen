import Foundation

/// Giá trị AMF0 tối thiểu cho RTMP command/metadata.
enum AMF {
    case number(Double)
    case bool(Bool)
    case string(String)
    case object([(String, AMF)])
    case ecmaArray([(String, AMF)])
    case array([AMF])
    case null
    case undefined

    var stringValue: String? { if case .string(let s) = self { return s }; return nil }
    var numberValue: Double? { if case .number(let n) = self { return n }; return nil }
    func property(_ key: String) -> AMF? {
        switch self {
        case .object(let p), .ecmaArray(let p): return p.first(where: { $0.0 == key })?.1
        default: return nil
        }
    }
}

// MARK: - Byte helpers

extension Array where Element == UInt8 {
    mutating func appendU16BE(_ v: Int) { append(UInt8((v >> 8) & 0xFF)); append(UInt8(v & 0xFF)) }
    mutating func appendU24BE(_ v: Int) {
        append(UInt8((v >> 16) & 0xFF)); append(UInt8((v >> 8) & 0xFF)); append(UInt8(v & 0xFF))
    }
    mutating func appendU32BE(_ v: UInt32) {
        append(UInt8((v >> 24) & 0xFF)); append(UInt8((v >> 16) & 0xFF))
        append(UInt8((v >> 8) & 0xFF)); append(UInt8(v & 0xFF))
    }
    mutating func appendU32LE(_ v: UInt32) {
        append(UInt8(v & 0xFF)); append(UInt8((v >> 8) & 0xFF))
        append(UInt8((v >> 16) & 0xFF)); append(UInt8((v >> 24) & 0xFF))
    }
}

// MARK: - Encode

enum AMF0Encoder {
    static func encode(_ values: [AMF]) -> [UInt8] {
        var out: [UInt8] = []
        for v in values { write(v, into: &out) }
        return out
    }

    private static func writeKey(_ k: String, into out: inout [UInt8]) {
        let b = Array(k.utf8)
        out.appendU16BE(b.count); out.append(contentsOf: b)
    }

    static func write(_ v: AMF, into out: inout [UInt8]) {
        switch v {
        case .number(let n):
            out.append(0x00)
            let bits = n.bitPattern
            for i in (0..<8).reversed() { out.append(UInt8((bits >> (UInt64(i) * 8)) & 0xFF)) }
        case .bool(let b):
            out.append(0x01); out.append(b ? 1 : 0)
        case .string(let s):
            let b = Array(s.utf8)
            if b.count > 0xFFFF {
                out.append(0x0C); out.appendU32BE(UInt32(b.count))
            } else {
                out.append(0x02); out.appendU16BE(b.count)
            }
            out.append(contentsOf: b)
        case .object(let props):
            out.append(0x03)
            for (k, val) in props { writeKey(k, into: &out); write(val, into: &out) }
            out.append(contentsOf: [0, 0, 9])
        case .ecmaArray(let props):
            out.append(0x08); out.appendU32BE(UInt32(props.count))
            for (k, val) in props { writeKey(k, into: &out); write(val, into: &out) }
            out.append(contentsOf: [0, 0, 9])
        case .array(let items):
            out.append(0x0A); out.appendU32BE(UInt32(items.count))
            for item in items { write(item, into: &out) }
        case .null:
            out.append(0x05)
        case .undefined:
            out.append(0x06)
        }
    }
}

// MARK: - Decode

struct AMF0Decoder {
    private let d: [UInt8]
    private var i = 0

    init(_ data: [UInt8]) { d = data }

    static func decodeAll(_ data: [UInt8]) -> [AMF] {
        var r = AMF0Decoder(data)
        var out: [AMF] = []
        while let v = r.next() { out.append(v) }
        return out
    }

    private mutating func u16() -> Int? {
        guard i + 2 <= d.count else { return nil }
        defer { i += 2 }
        return Int(d[i]) << 8 | Int(d[i + 1])
    }
    private mutating func u32() -> Int? {
        guard i + 4 <= d.count else { return nil }
        defer { i += 4 }
        return Int(d[i]) << 24 | Int(d[i + 1]) << 16 | Int(d[i + 2]) << 8 | Int(d[i + 3])
    }
    private mutating func str(_ len: Int) -> String? {
        guard i + len <= d.count else { return nil }
        defer { i += len }
        return String(decoding: d[i..<i + len], as: UTF8.self)
    }
    private mutating func props() -> [(String, AMF)]? {
        var out: [(String, AMF)] = []
        while true {
            guard i + 3 <= d.count else { return out }
            if d[i] == 0 && d[i + 1] == 0 && d[i + 2] == 9 { i += 3; return out }
            guard let kl = u16(), let k = str(kl), let v = next() else { return nil }
            out.append((k, v))
        }
    }

    mutating func next() -> AMF? {
        guard i < d.count else { return nil }
        let t = d[i]; i += 1
        switch t {
        case 0x00:
            guard i + 8 <= d.count else { return nil }
            var bits: UInt64 = 0
            for k in 0..<8 { bits = bits << 8 | UInt64(d[i + k]) }
            i += 8
            return .number(Double(bitPattern: bits))
        case 0x01:
            guard i < d.count else { return nil }
            defer { i += 1 }
            return .bool(d[i] != 0)
        case 0x02:
            guard let l = u16(), let s = str(l) else { return nil }
            return .string(s)
        case 0x0C:
            guard let l = u32(), let s = str(l) else { return nil }
            return .string(s)
        case 0x03:
            guard let p = props() else { return nil }
            return .object(p)
        case 0x08:
            guard u32() != nil, let p = props() else { return nil }
            return .ecmaArray(p)
        case 0x0A:
            guard let n = u32() else { return nil }
            var items: [AMF] = []
            for _ in 0..<n { guard let v = next() else { return nil }; items.append(v) }
            return .array(items)
        case 0x05: return .null
        case 0x06: return .undefined
        default: return nil
        }
    }
}

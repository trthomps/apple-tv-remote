import Foundation

/// Apple's OPACK serialization, the payload format of the Companion protocol.
public indirect enum OPACK: Equatable, Sendable {
    case null
    case bool(Bool)
    /// Negative numbers, which only the TV sends, are kept in two's complement.
    case int(UInt64)
    case double(Double)
    case string(String)
    case data(Data)
    case uuid(UUID)
    case array([OPACK])
    case dict([Entry])

    public struct Entry: Equatable, Sendable {
        public var key: OPACK
        public var value: OPACK
        public init(_ key: OPACK, _ value: OPACK) { self.key = key; self.value = value }
    }

    public enum DecodeError: Error { case truncated, badTag(UInt8), badReference, tooDeep, badString }

    public subscript(key: String) -> OPACK? {
        guard case .dict(let entries) = self else { return nil }
        return entries.first { $0.key == .string(key) }?.value
    }

    public var intValue: UInt64? {
        switch self {
        case .int(let v): v
        case .double(let v) where v >= 0 && v < 9e18: UInt64(v)
        default: nil
        }
    }
    public var doubleValue: Double? {
        switch self {
        case .int(let v): Double(Int64(bitPattern: v))
        case .double(let v): v
        default: nil
        }
    }
    public var stringValue: String? { if case .string(let v) = self { v } else { nil } }
    public var dataValue: Data? { if case .data(let v) = self { v } else { nil } }
    public var entries: [Entry]? { if case .dict(let v) = self { v } else { nil } }

    public mutating func set(_ key: String, _ value: OPACK) {
        guard case .dict(var entries) = self else { return }
        entries.removeAll { $0.key == .string(key) }
        entries.append(Entry(.string(key), value))
        self = .dict(entries)
    }

    // MARK: Encoding (never emits back-references, which are optional)

    public func encoded() -> Data {
        var out = Data()
        encode(into: &out)
        return out
    }

    private func encode(into out: inout Data) {
        switch self {
        case .null: out.append(0x04)
        case .bool(let v): out.append(v ? 0x01 : 0x02)
        case .uuid(let v):
            out.append(0x05)
            withUnsafeBytes(of: v.uuid) { out.append(contentsOf: $0) }
        case .int(let v):
            switch v {
            case ..<0x28: out.append(UInt8(v) + 8)
            // These are signed, so 200 needs two bytes. In one it would be -56.
            case ...0x7F: out.append(0x30); out.appendLE(v, bytes: 1)
            case ...0x7FFF: out.append(0x31); out.appendLE(v, bytes: 2)
            case ...0x7FFF_FFFF: out.append(0x32); out.appendLE(v, bytes: 4)
            default: out.append(0x33); out.appendLE(v, bytes: 8)
            }
        case .double(let v): out.append(0x36); out.appendLE(v.bitPattern, bytes: 8)
        case .string(let v):
            let bytes = Data(v.utf8)
            switch bytes.count {
            case ...0x20: out.append(0x40 + UInt8(bytes.count))
            case ...0xFF: out.append(0x61); out.appendLE(UInt64(bytes.count), bytes: 1)
            case ...0xFFFF: out.append(0x62); out.appendLE(UInt64(bytes.count), bytes: 2)
            default: out.append(0x63); out.appendLE(UInt64(bytes.count), bytes: 4)
            }
            out.append(bytes)
        case .data(let v):
            switch v.count {
            case ...0x20: out.append(0x70 + UInt8(v.count))
            case ...0xFF: out.append(0x91); out.appendLE(UInt64(v.count), bytes: 1)
            case ...0xFFFF: out.append(0x92); out.appendLE(UInt64(v.count), bytes: 2)
            default: out.append(0x93); out.appendLE(UInt64(v.count), bytes: 4)
            }
            out.append(v)
        case .array(let items):
            out.append(0xD0 + UInt8(min(items.count, 0xF)))
            items.forEach { $0.encode(into: &out) }
            if items.count >= 0xF { out.append(0x03) }
        case .dict(let entries):
            out.append(0xE0 + UInt8(min(entries.count, 0xF)))
            entries.forEach { $0.key.encode(into: &out); $0.value.encode(into: &out) }
            if entries.count >= 0xF { out.append(0x03) }
        }
    }

    // MARK: Decoding

    public init(decoding data: Data) throws {
        var decoder = Decoder(bytes: [UInt8](data))
        self = try decoder.next(depth: 0)
    }

    private struct Decoder {
        let bytes: [UInt8]
        var pos = 0
        /// Values that later 0xA0…0xC4 tags can point back to.
        var seen: [OPACK] = []

        mutating func take(_ count: Int) throws -> ArraySlice<UInt8> {
            guard count >= 0, count <= bytes.count - pos else { throw DecodeError.truncated }
            defer { pos += count }
            return bytes[pos..<pos + count]
        }

        mutating func takeLE(_ count: Int) throws -> UInt64 {
            try take(count).reversed().reduce(0) { $0 << 8 | UInt64($1) }
        }

        mutating func takeString(_ length: UInt64) throws -> OPACK {
            guard let string = String(bytes: try take(Int(clamping: length)), encoding: .utf8) else { throw DecodeError.badString }
            return .string(string)
        }

        mutating func atEndMarker() throws -> Bool {
            guard pos < bytes.count else { throw DecodeError.truncated }
            if bytes[pos] == 0x03 { pos += 1; return true }
            return false
        }

        mutating func next(depth: Int) throws -> OPACK {
            guard depth < 32 else { throw DecodeError.tooDeep }
            let tag = try take(1).first!
            let value: OPACK
            switch tag {
            case 0x01: return .bool(true)
            case 0x02: return .bool(false)
            case 0x04: return .null
            case 0x07: return .int(UInt64(bitPattern: -1))
            case 0x08...0x2F: return .int(UInt64(tag - 8))
            case 0x05:
                let b = Array(try take(16))
                value = .uuid(b.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) })
            case 0x06: value = .int(try takeLE(8))  // absolute time, kept raw
            case 0x30...0x33:
                let size = 1 << Int(tag & 0xF), unused = 64 - 8 * size
                value = .int(UInt64(bitPattern: Int64(bitPattern: try takeLE(size) << unused) >> unused))
            case 0x35: value = .double(Double(Float(bitPattern: UInt32(try takeLE(4)))))
            case 0x36: value = .double(Double(bitPattern: try takeLE(8)))
            case 0x40...0x60: value = try takeString(UInt64(tag - 0x40))
            case 0x61...0x64: value = try takeString(takeLE(1 << (Int(tag & 0xF) - 1)))
            case 0x70...0x90: value = .data(Data(try take(Int(tag - 0x70))))
            case 0x91...0x94:
                let length = try takeLE(1 << (Int(tag & 0xF) - 1))
                value = .data(Data(try take(Int(clamping: length))))
            case 0xA0...0xC0: return try reference(UInt64(tag - 0xA0))
            case 0xC1...0xC4: return try reference(takeLE(Int(tag - 0xC0)))
            case 0xD0...0xDF:
                var items: [OPACK] = []
                if tag == 0xDF {
                    while try !atEndMarker() { items.append(try next(depth: depth + 1)) }
                } else {
                    for _ in 0..<(tag & 0xF) { items.append(try next(depth: depth + 1)) }
                }
                return .array(items)
            case 0xE0...0xEF:
                var entries: [Entry] = []
                if tag == 0xEF {
                    while try !atEndMarker() { entries.append(Entry(try next(depth: depth + 1), try next(depth: depth + 1))) }
                } else {
                    for _ in 0..<(tag & 0xF) { entries.append(Entry(try next(depth: depth + 1), try next(depth: depth + 1))) }
                }
                return .dict(entries)
            default: throw DecodeError.badTag(tag)
            }
            if !seen.contains(value) { seen.append(value) }
            return value
        }

        func reference(_ index: UInt64) throws -> OPACK {
            guard index < UInt64(seen.count) else { throw DecodeError.badReference }
            return seen[Int(index)]
        }
    }
}

extension OPACK: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral,
    ExpressibleByBooleanLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
    public init(integerLiteral value: UInt64) { self = .int(value) }
    public init(floatLiteral value: Double) { self = .double(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(arrayLiteral elements: OPACK...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (OPACK, OPACK)...) { self = .dict(elements.map { Entry($0, $1) }) }
}

extension Data {
    mutating func appendLE(_ value: UInt64, bytes: Int) {
        for i in 0..<bytes { append(UInt8(truncatingIfNeeded: value >> (8 * UInt64(i)))) }
    }

    public init?(hex: String) {
        guard hex.count % 2 == 0 else { return nil }
        var out = Data(capacity: hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            out.append(byte)
            index = next
        }
        self = out
    }

    public var hex: String { map { String(format: "%02x", $0) }.joined() }
}

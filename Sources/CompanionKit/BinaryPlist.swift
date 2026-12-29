import Foundation

/// A small binary property list codec. Foundation's can't express the UID references that keyed
/// archives are made of, and the Apple TV's keyboard messages are keyed archives of private classes.
public indirect enum BPlist: Equatable, Sendable {
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case data(Data)
    case uid(Int)
    case array([BPlist])
    case dict([String: BPlist])
    case other

    public subscript(key: String) -> BPlist? { if case .dict(let d) = self { d[key] } else { nil } }
    public var stringValue: String? { if case .string(let v) = self { v } else { nil } }
    public var intValue: Int64? { if case .int(let v) = self { v } else { nil } }
    /// Any number.
    public var doubleValue: Double? {
        switch self {
        case .int(let v): Double(v)
        case .double(let v): v
        default: nil
        }
    }
    public var dataValue: Data? { if case .data(let v) = self { v } else { nil } }

    /// Follows `path` from `$top` through a keyed archive's object table.
    public func archived(_ path: String...) -> BPlist? {
        guard case .array(let objects)? = self["$objects"], var element = self["$top"] else { return nil }
        for key in path {
            guard var next = element[key] else { return nil }
            if case .uid(let index) = next {
                // Object 0 is the "$null" placeholder that stands for nil.
                guard index != 0, objects.indices.contains(index) else { return nil }
                next = objects[index]
            }
            element = next
        }
        return element
    }

    public func encoded() -> Data {
        var objects: [Data] = []
        // 2-byte references throughout: simple, and plenty for these messages.
        func ref(_ i: Int) -> Data { Data([UInt8(i >> 8), UInt8(i & 0xFF)]) }
        func header(_ kind: UInt8, _ count: Int) -> Data {
            if count < 15 { return Data([kind | UInt8(count)]) }
            return Data([kind | 0xF, 0x12]) + withUnsafeBytes(of: UInt32(count).bigEndian) { Data($0) }
        }
        func add(_ value: BPlist) -> Int {
            let index = objects.count
            objects.append(Data())
            switch value {
            case .bool(let v): objects[index] = Data([v ? 0x09 : 0x08])
            case .int(let v): objects[index] = Data([0x13]) + withUnsafeBytes(of: v.bigEndian) { Data($0) }
            case .double(let v): objects[index] = Data([0x23]) + withUnsafeBytes(of: v.bitPattern.bigEndian) { Data($0) }
            case .string(let v):
                if v.utf8.allSatisfy({ $0 < 0x80 }) {
                    objects[index] = header(0x50, v.utf8.count) + Data(v.utf8)
                } else {
                    let units = Array(v.utf16)
                    objects[index] = header(0x60, units.count) + Data(units.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] })
                }
            case .data(let v): objects[index] = header(0x40, v.count) + v
            case .uid(let v): objects[index] = Data([0x81]) + ref(v)
            case .array(let items):
                let refs = items.map(add)
                objects[index] = header(0xA0, items.count) + refs.reduce(Data()) { $0 + ref($1) }
            case .dict(let dict):
                let pairs = dict.sorted { $0.key < $1.key }
                let keys = pairs.map { add(.string($0.key)) }
                let values = pairs.map { add($0.value) }
                objects[index] = header(0xD0, pairs.count) + (keys + values).reduce(Data()) { $0 + ref($1) }
            case .other: objects[index] = Data([0x00])
            }
            return index
        }
        _ = add(self)

        var out = Data("bplist00".utf8)
        var offsets = Data()
        for object in objects {
            withUnsafeBytes(of: UInt32(out.count).bigEndian) { offsets.append(contentsOf: $0) }
            out.append(object)
        }
        let table = out.count
        out.append(offsets)
        out.append(Data([0, 0, 0, 0, 0, 0, 4, 2]))
        for value in [objects.count, 0, table] {
            withUnsafeBytes(of: UInt64(value).bigEndian) { out.append(contentsOf: $0) }
        }
        return out
    }

    public init?(decoding data: Data) {
        let bytes = [UInt8](data)
        guard bytes.count >= 40, bytes.starts(with: Array("bplist0".utf8)) else { return nil }
        func number(_ at: Int, _ size: Int) -> Int? {
            guard at >= 0, size > 0, size <= 8, at <= bytes.count - size else { return nil }
            let value = bytes[at..<at + size].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            return Int(exactly: value)
        }
        let trailer = bytes.count - 32
        let offsetSize = Int(bytes[trailer + 6]), refSize = Int(bytes[trailer + 7])
        guard let count = number(trailer + 8, 8), count <= bytes.count, let top = number(trailer + 16, 8),
              let table = number(trailer + 24, 8), table < bytes.count else { return nil }
        var budget = 20_000  // stops crafted archives that expand exponentially

        func object(_ index: Int, _ depth: Int) -> BPlist? {
            budget -= 1
            guard depth < 32, budget > 0, index < count, let at = number(table + index * offsetSize, offsetSize),
                  at < trailer else { return nil }
            let kind = bytes[at] & 0xF0, low = Int(bytes[at] & 0xF)
            var body = at + 1, length = low
            if [0x40, 0x50, 0x60, 0xA0, 0xD0].contains(kind), low == 0xF {
                guard body < trailer, bytes[body] & 0xF0 == 0x10, bytes[body] & 0xF <= 3 else { return nil }
                let size = 1 << Int(bytes[body] & 0xF)
                guard let real = number(body + 1, size) else { return nil }
                length = real
                body += 1 + size
            }
            func slice(_ size: Int) -> ArraySlice<UInt8>? {
                size >= 0 && size <= trailer - body ? bytes[body..<body + size] : nil
            }
            func refs(_ n: Int) -> [Int]? {
                guard n <= bytes.count else { return nil }
                let list = (0..<n).compactMap { number(body + $0 * refSize, refSize) }
                return list.count == n ? list : nil
            }
            switch kind {
            case 0x00 where low == 8 || low == 9: return .bool(low == 9)
            case 0x10:
                // Unsigned numbers can come as 16 bytes, though only the last 8 matter.
                guard low <= 4, let raw = slice(1 << low)?.suffix(8) else { return .other }
                return .int(Int64(bitPattern: raw.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }))
            case 0x20:
                guard low == 2 || low == 3, let raw = slice(1 << low) else { return .other }
                let bits = raw.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
                return .double(low == 3 ? Double(bitPattern: bits) : Double(Float(bitPattern: UInt32(bits))))
            case 0x40: return slice(length).map { .data(Data($0)) }
            case 0x50: return slice(length).flatMap { String(bytes: $0, encoding: .ascii) }.map { .string($0) }
            case 0x60:
                guard length <= bytes.count else { return nil }
                return slice(length * 2).flatMap { String(bytes: $0, encoding: .utf16BigEndian) }.map { .string($0) }
            case 0x80: return number(body, low + 1).map { .uid($0) }
            case 0xA0:
                guard let refs = refs(length) else { return nil }
                let items = refs.compactMap { object($0, depth + 1) }
                return items.count == length ? .array(items) : nil
            case 0xD0:
                guard length <= bytes.count, let refs = refs(length * 2) else { return nil }
                var dict: [String: BPlist] = [:]
                for i in 0..<length {
                    guard let key = object(refs[i], depth + 1)?.stringValue,
                          let value = object(refs[i + length], depth + 1) else { return nil }
                    dict[key] = value
                }
                return .dict(dict)
            default: return .other
            }
        }
        guard let root = object(top, 0) else { return nil }
        self = root
    }
}

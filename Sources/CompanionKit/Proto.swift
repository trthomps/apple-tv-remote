import Foundation

/// A Protocol Buffers message without a schema: just numbered fields.
public struct Proto: Equatable, Sendable, ExpressibleByDictionaryLiteral {
    public enum Value: Equatable, Sendable {
        case varint(UInt64)
        case fixed64(UInt64)
        case fixed32(UInt32)
        case bytes(Data)

        public static func int(_ v: Int) -> Value { .varint(UInt64(bitPattern: Int64(v))) }
        public static func bool(_ v: Bool) -> Value { .varint(v ? 1 : 0) }
        public static func double(_ v: Double) -> Value { .fixed64(v.bitPattern) }
        public static func float(_ v: Double) -> Value { .fixed32(Float(v).bitPattern) }
        public static func string(_ v: String) -> Value { .bytes(Data(v.utf8)) }
        public static func message(_ v: Proto) -> Value { .bytes(v.encoded()) }
    }

    public struct Field: Equatable, Sendable {
        public var number: Int
        public var value: Value
    }

    public private(set) var fields: [Field]

    public init(dictionaryLiteral elements: (Int, Value)...) { fields = elements.map { Field(number: $0, value: $1) } }

    // MARK: Reading. As in the format itself, the last of several values counts.

    private subscript(number: Int) -> Value? { fields.last { $0.number == number }?.value }

    public func has(_ number: Int) -> Bool { self[number] != nil }
    public func int(_ number: Int) -> Int? { if case .varint(let v)? = self[number] { Int(truncatingIfNeeded: v) } else { nil } }
    public func bool(_ number: Int) -> Bool? { int(number).map { $0 != 0 } }
    public func data(_ number: Int) -> Data? { if case .bytes(let v)? = self[number] { v } else { nil } }
    public func string(_ number: Int) -> String? { data(number).flatMap { String(data: $0, encoding: .utf8) } }
    public func message(_ number: Int) -> Proto? { data(number).flatMap(Proto.init(decoding:)) }
    public func messages(_ number: Int) -> [Proto] {
        fields.compactMap { if $0.number == number, case .bytes(let v) = $0.value { Proto(decoding: v) } else { nil } }
    }
    /// A `double` or `float`. Nil if it isn't a finite number.
    public func number(_ number: Int) -> Double? {
        let value: Double? = switch self[number] {
        case .fixed64(let v): Double(bitPattern: v)
        case .fixed32(let v): Double(Float(bitPattern: v))
        default: nil
        }
        return value.flatMap { $0.isFinite ? $0 : nil }
    }

    // MARK: Changing

    public mutating func set(_ number: Int, _ value: Value) {
        fields.removeAll { $0.number == number }
        fields.append(Field(number: number, value: value))
    }

    public mutating func remove(_ number: Int) { fields.removeAll { $0.number == number } }

    /// Replaces every field that `other` has.
    public mutating func update(with other: Proto) {
        let numbers = Set(other.fields.map(\.number))
        fields.removeAll { numbers.contains($0.number) }
        fields += other.fields
    }

    // MARK: Coding

    public static func varint(_ value: UInt64) -> Data {
        var out = Data(), rest = value
        while rest >= 0x80 {
            out.append(UInt8(rest & 0x7F) | 0x80)
            rest >>= 7
        }
        out.append(UInt8(rest))
        return out
    }

    /// Takes a varint off the front of `data`.
    public static func takeVarint(_ data: inout Data) -> UInt64? {
        var value: UInt64 = 0
        for (index, byte) in data.prefix(10).enumerated() {
            value |= UInt64(byte & 0x7F) << UInt64(7 * index)
            if byte & 0x80 == 0 {
                data = data.dropFirst(index + 1)
                return value
            }
        }
        return nil
    }

    public func encoded() -> Data {
        var out = Data()
        for field in fields {
            func key(_ type: Int) -> Data { Self.varint(UInt64(field.number << 3 | type)) }
            switch field.value {
            case .varint(let v): out += key(0) + Self.varint(v)
            case .fixed64(let v): out += key(1); out.appendLE(v, bytes: 8)
            case .bytes(let v): out += key(2) + Self.varint(UInt64(v.count)) + v
            case .fixed32(let v): out += key(5); out.appendLE(UInt64(v), bytes: 4)
            }
        }
        return out
    }

    public init?(decoding data: Data) {
        fields = []
        var rest = data
        func littleEndian(_ count: Int) -> UInt64? {
            guard rest.count >= count else { return nil }
            defer { rest = rest.dropFirst(count) }
            return rest.prefix(count).reversed().reduce(0) { $0 << 8 | UInt64($1) }
        }
        while !rest.isEmpty {
            guard let key = Self.takeVarint(&rest), (1..<1 << 29).contains(key >> 3) else { return nil }
            let number = Int(key >> 3)
            let value: Value
            switch key & 7 {
            case 0:
                guard let v = Self.takeVarint(&rest) else { return nil }
                value = .varint(v)
            case 1:
                guard let v = littleEndian(8) else { return nil }
                value = .fixed64(v)
            case 2:
                guard let length = Self.takeVarint(&rest), length <= UInt64(rest.count) else { return nil }
                value = .bytes(Data(rest.prefix(Int(length))))
                rest = rest.dropFirst(Int(length))
            case 5:
                guard let v = littleEndian(4) else { return nil }
                value = .fixed32(UInt32(v))
            default: return nil
            }
            fields.append(Field(number: number, value: value))
        }
    }
}

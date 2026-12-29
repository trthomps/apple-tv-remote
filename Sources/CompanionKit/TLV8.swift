import Foundation

/// The tag-length-value format used by HomeKit-style pairing.
public struct TLV8: Sendable {
    public enum Tag: UInt8, Sendable {
        case method = 0x00, identifier = 0x01, salt = 0x02, publicKey = 0x03, proof = 0x04
        case encryptedData = 0x05, state = 0x06, error = 0x07, backOff = 0x08, signature = 0x0A, name = 0x11
    }

    private var values: [UInt8: Data] = [:]
    private var order: [UInt8] = []

    public init(_ items: [(Tag, Data)] = []) {
        for (tag, value) in items { append(tag.rawValue, value) }
    }

    public init(decoding data: Data) throws {
        let bytes = [UInt8](data)
        var pos = 0
        while pos < bytes.count {
            guard pos + 2 <= bytes.count, pos + 2 + Int(bytes[pos + 1]) <= bytes.count else {
                throw CompanionError.malformed("pairing data is truncated")
            }
            let end = pos + 2 + Int(bytes[pos + 1])
            append(bytes[pos], Data(bytes[pos + 2..<end]))  // repeated tags continue a long value
            pos = end
        }
    }

    private mutating func append(_ tag: UInt8, _ value: Data) {
        if values[tag] == nil { order.append(tag) }
        values[tag, default: Data()].append(value)
    }

    public subscript(tag: Tag) -> Data? { values[tag.rawValue] }

    public func encoded() -> Data {
        var out = Data()
        for tag in order {
            var rest = values[tag]![...]
            while !rest.isEmpty {
                let chunk = rest.prefix(255)
                out.append(tag)
                out.append(UInt8(chunk.count))
                out.append(chunk)
                rest = rest.dropFirst(chunk.count)
            }
        }
        return out
    }
}

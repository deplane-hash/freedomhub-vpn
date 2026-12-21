import Foundation

enum WireError: Error { case invalidFrame }
enum Profile: String, CaseIterable {
    case balanced = "Balanced", uniform = "Uniform"
    var flag: UInt16 { self == .uniform ? 1 : 0 }
    var sizes: [Int] {
        self == .uniform ? [1536] : [256, 512, 1024, 1536, 2048, 3072, 4096, 6144, 8192, 12288, 16384, 24576, 32768]
    }
}

struct RillFrame: Equatable {
    var kind: UInt8
    var lease: Data
    var generation: UInt32
    var messageID: UInt64
    var payload: Data

    func encode(profile: Profile) throws -> Data {
        guard lease.count == 16, messageID > 0 else { throw WireError.invalidFrame }
        let used = 36 + payload.count
        guard let total = profile.sizes.first(where: { $0 >= used }) else { throw WireError.invalidFrame }
        var result = Data()
        result.appendInteger(UInt16(total))
        result.appendInteger(UInt16(used))
        result.append(3)
        result.append(kind)
        result.appendInteger(profile.flag)
        result.append(lease)
        result.appendInteger(generation)
        result.appendInteger(messageID)
        result.append(payload)
        result.append(Data(repeating: 0, count: total - used))
        return result
    }

    static func decode(_ data: Data, profile: Profile) throws -> RillFrame {
        let bytes = Array(data)
        guard bytes.count >= 36 else { throw WireError.invalidFrame }
        func read(_ start: Int, _ count: Int) -> UInt64 {
            bytes[start..<(start + count)].reduce(0) { ($0 << 8) | UInt64($1) }
        }
        let total = Int(read(0, 2)), used = Int(read(2, 2))
        guard total == bytes.count, used >= 36, used <= total,
              profile.sizes.first(where: { $0 >= used }) == total,
              bytes[4] == 3, read(6, 2) == UInt64(profile.flag),
              read(28, 8) != 0, bytes[used..<total].allSatisfy({ $0 == 0 })
        else { throw WireError.invalidFrame }
        return RillFrame(kind: bytes[5], lease: Data(bytes[8..<24]),
                         generation: UInt32(read(24, 4)), messageID: read(28, 8),
                         payload: Data(bytes[36..<used]))
    }
}

private extension Data {
    mutating func appendInteger<T: FixedWidthInteger>(_ value: T) {
        var big = value.bigEndian
        Swift.withUnsafeBytes(of: &big) { append(contentsOf: $0) }
    }
}

enum WireChecks {
    static func run(profile: Profile) throws -> [String] {
        let frame = RillFrame(kind: 1, lease: Data(repeating: 0, count: 16),
                              generation: 0, messageID: 1,
                              payload: Data((0..<16).map { UInt8($0) }))
        let encoded = try frame.encode(profile: profile)
        let decoded = try RillFrame.decode(encoded, profile: profile)
        guard decoded == frame else { throw WireError.invalidFrame }
        var damaged = encoded
        damaged[damaged.count - 1] = 1
        do {
            _ = try RillFrame.decode(damaged, profile: profile)
            throw CheckError.acceptedCorruption
        } catch WireError.invalidFrame {}
        return ["Wire version 3", "Frame size: \(encoded.count) bytes", "Round trip passed", "Invalid padding rejected"]
    }
    enum CheckError: Error { case acceptedCorruption }
}

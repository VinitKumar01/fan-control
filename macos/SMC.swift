// Minimal AppleSMC client (IOKit user client, no kext, no dependencies).
import Foundation
import IOKit

struct SMCValue {
    let type: String
    let bytes: [UInt8]

    var number: Double? {
        switch (type, bytes.count) {
        case ("flt ", 4): return Double(bytes.withUnsafeBytes { $0.loadUnaligned(as: Float.self) })
        case ("ui8 ", 1): return Double(bytes[0])
        case ("ui16", 2): return Double(UInt16(bytes[0]) << 8 | UInt16(bytes[1]))
        default: return nil
        }
    }
}

final class SMC {
    // Layout of the kernel's 80-byte SMCParamStruct.
    private enum Offset {
        static let key = 0, size = 28, type = 32, result = 40, command = 42, index = 44, data = 48
        static let total = 80
    }
    private enum Command: UInt8 { case read = 5, write = 6, keyAtIndex = 8, keyInfo = 9 }

    private var connection: io_connect_t = 0

    init?() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard IOServiceOpen(service, mach_task_self_, 0, &connection) == KERN_SUCCESS else { return nil }
    }

    deinit { IOServiceClose(connection) }

    private static func code(_ s: String) -> UInt32 { s.utf8.reduce(0) { $0 << 8 | UInt32($1) } }

    private static func text(_ v: UInt32) -> String {
        String(bytes: [24, 16, 8, 0].map { UInt8((v >> $0) & 0xff) }, encoding: .ascii) ?? "????"
    }

    private static func put(_ buffer: inout [UInt8], _ at: Int, _ value: UInt32) {
        for i in 0..<4 { buffer[at + i] = UInt8((value >> (8 * i)) & 0xff) }
    }

    private static func get(_ buffer: [UInt8], _ at: Int) -> UInt32 {
        (0..<4).reduce(0) { $0 | UInt32(buffer[at + $1]) << (8 * $1) }
    }

    private func call(_ input: [UInt8]) -> [UInt8]? {
        var input = input
        var output = [UInt8](repeating: 0, count: Offset.total)
        var size = Offset.total
        let status = IOConnectCallStructMethod(connection, 2, &input, Offset.total, &output, &size)
        return status == KERN_SUCCESS && output[Offset.result] == 0 ? output : nil
    }

    private func request(_ key: String, _ command: Command) -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: Offset.total)
        Self.put(&buffer, Offset.key, Self.code(key))
        buffer[Offset.command] = command.rawValue
        return buffer
    }

    private func info(_ key: String) -> (size: Int, type: String)? {
        guard let out = call(request(key, .keyInfo)) else { return nil }
        let size = Int(Self.get(out, Offset.size))
        guard size > 0, size <= 32 else { return nil }
        return (size, Self.text(Self.get(out, Offset.type)))
    }

    func read(_ key: String) -> SMCValue? {
        guard let info = info(key) else { return nil }
        var input = request(key, .read)
        Self.put(&input, Offset.size, UInt32(info.size))
        guard let out = call(input) else { return nil }
        return SMCValue(type: info.type, bytes: Array(out[Offset.data..<Offset.data + info.size]))
    }

    func number(_ key: String) -> Double? { read(key)?.number }

    /// Writes a number using the key's own declared type. Requires root.
    @discardableResult
    func write(_ key: String, _ value: Double) -> Bool {
        guard let info = info(key) else { return false }
        let bytes: [UInt8]
        switch (info.type, info.size) {
        case ("flt ", 4): bytes = withUnsafeBytes(of: Float(value)) { Array($0) }
        case ("ui8 ", 1): bytes = [UInt8(max(0, min(255, value)))]
        default: return false
        }
        var input = request(key, .write)
        Self.put(&input, Offset.size, UInt32(info.size))
        input.replaceSubrange(Offset.data..<Offset.data + bytes.count, with: bytes)
        return call(input) != nil
    }

    func allKeys() -> [String] {
        guard let raw = read("#KEY") else { return [] }
        let count = raw.bytes.reduce(0) { $0 << 8 | Int($1) }
        return (0..<count).compactMap { index in
            var input = [UInt8](repeating: 0, count: Offset.total)
            input[Offset.command] = Command.keyAtIndex.rawValue
            Self.put(&input, Offset.index, UInt32(index))
            return call(input).map { Self.text(Self.get($0, Offset.key)) }
        }
    }
}

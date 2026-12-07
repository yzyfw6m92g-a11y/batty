import Foundation
import IOKit

/// Talks to the Mac's System Management Controller: the chip that runs the fans and holds the
/// temperature sensors. Reading needs no special rights; writing (fan speeds) needs root.
public final class SMC {
    public struct Value {
        public let type: String
        public let bytes: [UInt8]

        /// The value as a number, for the types fans and temperatures use.
        public var number: Double? {
            switch type {
            case "flt ":
                guard bytes.count >= 4 else { return nil }
                return Double(Float(bitPattern: UInt32(bytes[0]) | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24))
            case "ui8 ": return bytes.first.map(Double.init)
            case "ui16": return bytes.count >= 2 ? Double(UInt16(bytes[0]) << 8 | UInt16(bytes[1])) : nil
            case "ui32": return bytes.count >= 4 ? Double(UInt32(bytes[0]) << 24 | UInt32(bytes[1]) << 16 | UInt32(bytes[2]) << 8 | UInt32(bytes[3])) : nil
            case "fpe2": return bytes.count >= 2 ? Double(UInt16(bytes[0]) << 8 | UInt16(bytes[1])) / 4 : nil   // Intel fans
            case "sp78": return bytes.count >= 2 ? Double(Int16(bitPattern: UInt16(bytes[0]) << 8 | UInt16(bytes[1]))) / 256 : nil   // Intel temperatures
            default: return nil
            }
        }
    }

    // The layout the SMC driver expects (AppleSMC's SMCParamStruct), 80 bytes.
    private struct Param {
        var key: UInt32 = 0
        var vers: (UInt8, UInt8, UInt8, UInt8, UInt16) = (0, 0, 0, 0, 0)
        var pLimit: (UInt16, UInt16, UInt32, UInt32, UInt32) = (0, 0, 0, 0, 0)
        var dataSize: UInt32 = 0
        var dataType: UInt32 = 0
        var dataAttributes: UInt8 = 0
        var padding: (UInt8, UInt8, UInt8) = (0, 0, 0)   // the driver's struct nests these three, padded to 12 bytes
        var result: UInt8 = 0
        var status: UInt8 = 0
        var data8: UInt8 = 0
        var data32: UInt32 = 0
        var bytes: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                    UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8)
            = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    }

    private var connection: io_connect_t = 0

    public init?() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard IOServiceOpen(service, mach_task_self_, 0, &connection) == kIOReturnSuccess else { return nil }
    }

    deinit { IOServiceClose(connection) }

    private static func code(_ key: String) -> UInt32 {
        key.utf8.prefix(4).reduce(0) { $0 << 8 | UInt32($1) }
    }

    private static func text(_ code: UInt32) -> String {
        String(bytes: [UInt8(code >> 24 & 0xFF), UInt8(code >> 16 & 0xFF), UInt8(code >> 8 & 0xFF), UInt8(code & 0xFF)], encoding: .ascii) ?? ""
    }

    private func call(_ input: inout Param) -> Param? {
        var output = Param()
        var size = MemoryLayout<Param>.stride
        let result = IOConnectCallStructMethod(connection, 2, &input, MemoryLayout<Param>.stride, &output, &size)
        return result == kIOReturnSuccess && output.result == 0 ? output : nil
    }

    private func info(_ key: String) -> (size: UInt32, type: UInt32)? {
        var input = Param()
        input.key = Self.code(key)
        input.data8 = 9
        guard let output = call(&input), output.dataSize > 0, output.dataSize <= 32 else { return nil }
        return (output.dataSize, output.dataType)
    }

    public func read(_ key: String) -> Value? {
        guard let info = info(key) else { return nil }
        var input = Param()
        input.key = Self.code(key)
        input.dataSize = info.size
        input.data8 = 5
        guard let output = call(&input) else { return nil }
        let all = withUnsafeBytes(of: output.bytes) { Array($0) }
        return Value(type: Self.text(info.type), bytes: Array(all.prefix(Int(info.size))))
    }

    /// Writes a number in the key's own format. False when the key is missing, of a type this
    /// doesn't know, or the controller refuses (not root).
    public func write(_ key: String, number: Double) -> Bool {
        guard let info = info(key) else { return false }
        var data: [UInt8]
        switch Self.text(info.type) {
        case "flt ":
            let bits = Float(number).bitPattern
            data = [UInt8(bits & 0xFF), UInt8(bits >> 8 & 0xFF), UInt8(bits >> 16 & 0xFF), UInt8(bits >> 24 & 0xFF)]
        case "ui8 ": data = [UInt8(max(0, min(255, number)))]
        case "ui16": let v = UInt16(max(0, min(65535, number))); data = [UInt8(v >> 8), UInt8(v & 0xFF)]
        case "fpe2": let v = UInt16(max(0, min(16383, number)) * 4); data = [UInt8(v >> 8), UInt8(v & 0xFF)]
        default: return false
        }
        guard data.count == Int(info.size) else { return false }
        var input = Param()
        input.key = Self.code(key)
        input.dataSize = info.size
        input.data8 = 6
        withUnsafeMutableBytes(of: &input.bytes) { buffer in
            for (i, byte) in data.enumerated() { buffer[i] = byte }
        }
        return call(&input) != nil
    }

    /// Every key the controller has (a couple of thousand; takes a moment, so do it once).
    public func allKeys() -> [String] {
        guard let count = read("#KEY")?.number else { return [] }
        var keys: [String] = []
        for index in 0..<UInt32(count) {
            var input = Param()
            input.data8 = 8
            input.data32 = index
            if let output = call(&input) { keys.append(Self.text(output.key)) }
        }
        return keys
    }
}

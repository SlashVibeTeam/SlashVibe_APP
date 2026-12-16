import Foundation

/// The client half of a WebSocket connection's framing (RFC 6455). No extension is negotiated, so a frame with a reserved
/// bit set is a fault; a client sends masked frames and the server sends unmasked ones.
enum WebSocketFrame {

    struct Frame: Equatable {
        let isFinal: Bool
        let opcode: UInt8
        let payload: Data
    }

    enum Opcode {
        static let continuation: UInt8 = 0x0
        static let text: UInt8 = 0x1
        static let binary: UInt8 = 0x2
        static let close: UInt8 = 0x8
        static let ping: UInt8 = 0x9
        static let pong: UInt8 = 0xA
    }

    /// The largest message this client assembles — the daemon's own limit for an unfragmented message.
    static let maxMessageBytes = 16 * 1024 * 1024

    enum Failure: Error, Equatable {
        /// A reserved bit, a control frame that is fragmented or long, or a length spelled with more bytes than its value needs.
        case malformed(String)
    }

    /// A masked client frame carrying `payload`.
    static func client(opcode: UInt8, payload: Data, isFinal: Bool = true) -> Data {
        var frame = Data([isFinal ? 0x80 | opcode : opcode])
        let mask = randomMask()
        let length = payload.count
        if length < 126 {
            frame.append(0x80 | UInt8(length))
        } else if length < 65_536 {
            frame.append(0x80 | 126)
            frame.append(contentsOf: bigEndian(UInt16(length)))
        } else {
            frame.append(0x80 | 127)
            frame.append(contentsOf: bigEndian(UInt64(length)))
        }
        frame.append(contentsOf: mask)
        var masked = Data(count: length)
        for (index, byte) in payload.enumerated() {
            masked[index] = byte ^ mask[index % 4]
        }
        frame.append(masked)
        return frame
    }

    /// The frame at the front of `buffer`, which then loses the frame's bytes; nil while `buffer` holds an incomplete frame.
    static func take(from buffer: inout [UInt8]) throws -> Frame? {
        guard buffer.count >= 2 else { return nil }
        let first = buffer[0]
        let second = buffer[1]
        let isFinal = first & 0x80 != 0
        let opcode = first & 0x0F
        guard first & 0x70 == 0 else { throw Failure.malformed("reserved bit set") }
        guard second & 0x80 == 0 else { throw Failure.malformed("a masked server frame") }
        var length = Int(second & 0x7F)
        var offset = 2
        switch length {
        case 126:
            guard buffer.count >= 4 else { return nil }
            length = Int(buffer[2]) << 8 | Int(buffer[3])
            guard length >= 126 else { throw Failure.malformed("a 16-bit length below 126") }
            offset = 4
        case 127:
            guard buffer.count >= 10 else { return nil }
            let spelled = buffer[2..<10].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            guard let value = Int(exactly: spelled), value >= 65_536 else {
                throw Failure.malformed("a 64-bit length out of range or below 65536")
            }
            length = value
            offset = 10
        default:
            break
        }
        if opcode >= Opcode.close, !isFinal || length > 125 {
            throw Failure.malformed("a control frame that is fragmented or long")
        }
        guard buffer.count >= offset + length else { return nil }
        let payload = Data(buffer[offset ..< offset + length])
        buffer.removeFirst(offset + length)
        return Frame(isFinal: isFinal, opcode: opcode, payload: payload)
    }

    private static func randomMask() -> [UInt8] {
        var mask = [UInt8](repeating: 0, count: 4)
        for index in mask.indices {
            mask[index] = UInt8.random(in: .min ... .max)
        }
        return mask
    }

    private static func bigEndian<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
        withUnsafeBytes(of: value.bigEndian) { Array($0) }
    }
}

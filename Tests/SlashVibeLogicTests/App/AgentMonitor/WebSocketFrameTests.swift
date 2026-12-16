import Foundation
import Testing
@testable import SlashVibeInfrastructure

private let frameLengths = [0, 1, 125, 126, 127, 65_535, 65_536]

/// `WebSocketFrame`: a client frame carries its payload behind a mask, a server frame reads back as it was sent, a frame
/// that is not whole yet waits, and a frame that breaks the protocol is a fault.
@Suite struct WebSocketFrameTests {

    private typealias Opcode = WebSocketFrame.Opcode

    /// The server's side of the framing, which the code under test never needs: a frame without a mask.
    private func serverText(_ payload: Data) -> [UInt8] {
        var wire: [UInt8] = [0x80 | Opcode.text]
        switch payload.count {
        case ..<126:
            wire.append(UInt8(payload.count))
        case ..<65_536:
            wire.append(126)
            wire.append(contentsOf: [UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)])
        default:
            wire.append(127)
            wire.append(contentsOf: (0..<8).map { UInt8((payload.count >> (8 * (7 - $0))) & 0xFF) })
        }
        return wire + Array(payload)
    }

    /// What a server reads off a client frame: the payload behind the mask.
    private func payloadBehindMask(_ frame: [UInt8]) -> Data {
        var offset = 2
        var length = Int(frame[1] & 0x7F)
        if length == 126 {
            length = Int(frame[2]) << 8 | Int(frame[3])
            offset = 4
        } else if length == 127 {
            length = frame[2..<10].reduce(0) { $0 << 8 | Int($1) }
            offset = 10
        }
        let mask = Array(frame[offset ..< offset + 4])
        return Data(frame[offset + 4 ..< offset + 4 + length].enumerated().map { $0.element ^ mask[$0.offset % 4] })
    }

    @Test(arguments: frameLengths)
    func aClientTextFrameCarriesItsPayloadBehindAMask(length: Int) {
        let payload = Data((0..<length).map { UInt8($0 % 251) })

        let frame = Array(WebSocketFrame.client(opcode: Opcode.text, payload: payload))

        #expect(frame[0] == 0x80 | Opcode.text)
        #expect(frame[1] & 0x80 != 0)
        #expect(payloadBehindMask(frame) == payload)
    }

    @Test(arguments: frameLengths)
    func aServerFrameReadsBackAsItWasSentWhateverItsLength(length: Int) throws {
        let payload = Data((0..<length).map { UInt8($0 % 251) })
        var wire = serverText(payload)

        let frame = try WebSocketFrame.take(from: &wire)

        #expect(frame == WebSocketFrame.Frame(isFinal: true, opcode: Opcode.text, payload: payload))
        #expect(wire.isEmpty)
    }

    @Test func aFrameIsTakenOnlyOnceAllItsBytesArrived() throws {
        let wire = serverText(Data(repeating: 0x41, count: 300))
        var partial = Array(wire[..<5])

        let beforeAnyBody = try WebSocketFrame.take(from: &partial)
        partial += wire[5..<9]
        let beforeWholeBody = try WebSocketFrame.take(from: &partial)
        partial += wire[9...]
        let whole = try WebSocketFrame.take(from: &partial)

        #expect(beforeAnyBody == nil)
        #expect(beforeWholeBody == nil)
        #expect(whole?.payload.count == 300)
        #expect(partial.isEmpty)
    }

    /// Each of these breaks a rule no extension relaxes here: a reserved bit, a masked server frame, a length spelled
    /// with more bytes than its value needs, a control frame that is fragmented or long.
    @Test(arguments: [
        ([0x41, 0x00], "reserved bit set"),
        ([0x81, 0x80, 0x00, 0x00, 0x00, 0x00], "a masked server frame"),
        ([0x81, 126, 0x00, 0x7D], "a 16-bit length below 126"),
        ([0x81, 127, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xF9, 0x99], "a 64-bit length out of range or below 65536"),
        ([0x09, 0x00], "a control frame that is fragmented or long"),
        ([0x89, 126, 0x00, 0xC8], "a control frame that is fragmented or long"),
    ])
    func aFrameThatBreaksTheProtocolIsAFault(bytes: [UInt8], reason: String) {
        var wire = bytes

        #expect(throws: WebSocketFrame.Failure.malformed(reason)) {
            try WebSocketFrame.take(from: &wire)
        }
    }
}

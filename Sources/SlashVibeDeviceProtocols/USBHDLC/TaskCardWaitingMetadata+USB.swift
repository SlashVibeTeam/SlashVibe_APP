import Foundation

extension TaskCardWaitingMetadata {
    /// Field 9 accompanies the Waiting question in field 8.
    var usbField: Data {
        var flags: UInt8 = 0
        if canSkip { flags |= 1 }
        if canOpen { flags |= 2 }
        if completingOnMac { flags |= 4 }
        return Data([1, flags]) + USBBinaryCodec.uint16(index) + USBBinaryCodec.uint16(total)
    }
}

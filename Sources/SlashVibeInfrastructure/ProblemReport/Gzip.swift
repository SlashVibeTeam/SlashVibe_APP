import Foundation
import zlib

enum Gzip {
    /// A complete gzip file (header, deflate stream, CRC32 and length).
    static func compress(_ data: Data) -> Data {
        var stream = z_stream()
        // 16 added to the window bits asks zlib for the gzip wrapper instead of its own.
        let status = deflateInit2_(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, MAX_WBITS + 16, 8,
                                   Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        precondition(status == Z_OK, "zlib cannot start: \(status)")
        defer { deflateEnd(&stream) }
        var output = Data(count: Int(deflateBound(&stream, uLong(data.count))))
        let result = data.withUnsafeBytes { input in
            output.withUnsafeMutableBytes { buffer in
                stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: Bytef.self).baseAddress)
                stream.avail_in = uInt(input.count)
                stream.next_out = buffer.bindMemory(to: Bytef.self).baseAddress
                stream.avail_out = uInt(buffer.count)
                return deflate(&stream, Z_FINISH)
            }
        }
        // A buffer of `deflateBound` bytes always finishes in one call.
        precondition(result == Z_STREAM_END, "zlib did not finish: \(result)")
        output.count = Int(stream.total_out)
        return output
    }
}

import Darwin

struct POSIXCDCSystemCalls: @unchecked Sendable {
    typealias OpenResult = (descriptor: Int32, errorCode: Int32?)

    let open: @Sendable (String) -> OpenResult
    let setExclusive: @Sendable (Int32) -> Int32?
    let configureRawMode: @Sendable (Int32) -> Int32?
    let setDTRAndRTS: @Sendable (Int32) -> Int32?
    let flushInput: @Sendable (Int32) -> Void
    let close: @Sendable (Int32) -> Void
    var write: @Sendable (Int32, UnsafeRawBufferPointer) -> (count: Int, errorCode: Int32) = { descriptor, buffer in
        let count = Darwin.write(descriptor, buffer.baseAddress, buffer.count)
        return (count, count < 0 ? errno : 0)
    }
    var read: @Sendable (Int32, UnsafeMutableRawBufferPointer) -> (count: Int, errorCode: Int32) = { descriptor, buffer in
        let count = Darwin.read(descriptor, buffer.baseAddress, buffer.count)
        return (count, count < 0 ? errno : 0)
    }

    static let live = POSIXCDCSystemCalls(
        open: { path in
            let descriptor = Darwin.open(path, O_RDWR | O_NOCTTY | O_NONBLOCK | O_CLOEXEC)
            return descriptor >= 0 ? (descriptor, nil) : (descriptor, errno)
        },
        setExclusive: { descriptor in
            guard Darwin.ioctl(descriptor, TIOCEXCL) == 0 else { return errno }
            return nil
        },
        configureRawMode: { descriptor in
            var options = termios()
            guard tcgetattr(descriptor, &options) == 0 else { return errno }
            cfmakeraw(&options)
            cfsetspeed(&options, speed_t(B115200))
            options.c_cflag |= tcflag_t(CLOCAL | CREAD)
            guard tcsetattr(descriptor, TCSANOW, &options) == 0 else { return errno }
            return nil
        },
        setDTRAndRTS: { descriptor in
            var modemBits = Int32(TIOCM_DTR | TIOCM_RTS)
            guard Darwin.ioctl(descriptor, TIOCMBIS, &modemBits) == 0 else { return errno }
            return nil
        },
        flushInput: { descriptor in
            _ = tcflush(descriptor, TCIFLUSH)
        },
        close: { descriptor in
            Darwin.close(descriptor)
        }
    )
}

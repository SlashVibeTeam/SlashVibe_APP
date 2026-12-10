#!/usr/bin/env python3
"""Close and quickly reopen the Screen CDC port, and check that sys.protocol.hello is still answered.

Opens the port the way the device runtime helper does (POSIXCDCConnection.open:
O_NONBLOCK, TIOCEXCL, raw 115200, DTR|RTS, input flush), sends sys.protocol.hello every
500 ms up to ten times (CDCTransport.performHandshake), closes, waits --gap-ms and
repeats. When a hello goes unanswered, it asks for SVDBG:ID / SVDBG:STATUS on the debug
address and reports every byte the device sent, so a wedged control-message path can be
told apart from a device that sends nothing at all.

Quit SlashVibe first: the helper holds the port with TIOCEXCL. Python 3 standard library only.
"""

import argparse
import errno
import fcntl
import glob
import json
import os
import select
import struct
import sys
import termios
import time
import zlib

FLAG, ESCAPE = 0x7E, 0x7D
UI_CONTROL = 0x03
ADDRESS_CONTROL, ADDRESS_DEBUG = 2, 4
ADDRESS_NAMES = {1: "device", 2: "control", 3: "audio", 4: "debug", 5: "maintenance"}

TIOCEXCL = 0x2000740D
TIOCMBIS = 0x8004746C
TIOCMGET = 0x4004746A
TIOCM_DTR, TIOCM_RTS = 0x002, 0x004


def encode_frame(address, body):
    content = bytes([(address << 1) | 1, UI_CONTROL]) + body
    content += struct.pack("<I", zlib.crc32(content) & 0xFFFFFFFF)
    out = bytearray([FLAG])
    for byte in content:
        if byte in (FLAG, ESCAPE):
            out += bytes([ESCAPE, byte ^ 0x20])
        else:
            out.append(byte)
    out.append(FLAG)
    return bytes(out)


class Decoder:
    def __init__(self):
        self.buffer = bytearray()
        self.escaped = False
        self.bad = 0

    def feed(self, data):
        frames = []
        for byte in data:
            if byte == FLAG:
                if len(self.buffer) >= 6:
                    content = bytes(self.buffer)
                    crc = struct.unpack("<I", content[-4:])[0]
                    if zlib.crc32(content[:-4]) & 0xFFFFFFFF == crc and content[0] & 1:
                        frames.append((content[0] >> 1, content[2:-4]))
                    else:
                        self.bad += 1
                self.buffer.clear()
                self.escaped = False
            elif byte == ESCAPE:
                self.escaped = True
            else:
                self.buffer.append(byte ^ 0x20 if self.escaped else byte)
                self.escaped = False
        return frames


def control_request(request_id, method):
    body = json.dumps(
        {"id": request_id, "target": "ESP32P4", "method": method, "args": {}},
        separators=(",", ":"),
    )
    return encode_frame(ADDRESS_CONTROL, body.encode())


def open_port(path, keep_dtr):
    fd = os.open(path, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK | os.O_CLOEXEC)
    try:
        fcntl.ioctl(fd, TIOCEXCL)
        attrs = termios.tcgetattr(fd)
        attrs[0] = 0
        attrs[1] = 0
        attrs[3] = 0
        attrs[2] = (attrs[2] & ~(termios.CSIZE | termios.PARENB)) | termios.CS8 | termios.CLOCAL | termios.CREAD
        if keep_dtr:
            attrs[2] &= ~termios.HUPCL
        attrs[4] = attrs[5] = termios.B115200
        attrs[6][termios.VMIN] = 0
        attrs[6][termios.VTIME] = 0
        termios.tcsetattr(fd, termios.TCSANOW, attrs)
        fcntl.ioctl(fd, TIOCMBIS, struct.pack("I", TIOCM_DTR | TIOCM_RTS))
        termios.tcflush(fd, termios.TCIFLUSH)
    except Exception:
        os.close(fd)
        raise
    return fd


def modem_bits(fd):
    bits = struct.unpack("I", fcntl.ioctl(fd, TIOCMGET, struct.pack("I", 0)))[0]
    return "DTR=%d RTS=%d" % (bool(bits & TIOCM_DTR), bool(bits & TIOCM_RTS))


def read_for(fd, decoder, seconds, stats, until=None):
    deadline = time.monotonic() + seconds
    while True:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return None
        ready, _, _ = select.select([fd], [], [], min(remaining, 0.05))
        if not ready:
            continue
        try:
            data = os.read(fd, 4096)
        except OSError as error:
            if error.errno in (errno.EAGAIN, errno.EINTR):
                continue
            raise
        if not data:
            raise EOFError("CDC stream ended (device detached?)")
        stats["bytes"] += len(data)
        for address, body in decoder.feed(data):
            stats["frames"][address] = stats["frames"].get(address, 0) + 1
            if address == ADDRESS_DEBUG:
                stats["debug"].append(body.decode(errors="replace"))
            if until and until(address, body):
                return body


def is_hello_reply(address, body):
    if address != ADDRESS_CONTROL:
        return False
    try:
        message = json.loads(body)
    except ValueError:
        return False
    return message.get("id") == 1 and message.get("method") == "sys.protocol.hello"


def handshake(fd, decoder, stats, tries):
    started = time.monotonic()
    for _ in range(tries):
        os.write(fd, control_request(1, "sys.protocol.hello"))
        reply = read_for(fd, decoder, 0.5, stats, until=is_hello_reply)
        if reply is not None:
            return (time.monotonic() - started) * 1000, json.loads(reply)
    return None, None


def probe_debug(fd, decoder, stats):
    for command in ("SVDBG:ID", "SVDBG:STATUS"):
        os.write(fd, encode_frame(ADDRESS_DEBUG, command.encode()))
    read_for(fd, decoder, 1.5, stats)


def find_port():
    paths = sorted(glob.glob("/dev/cu.usbmodem*"))
    if len(paths) != 1:
        sys.exit("expected exactly one /dev/cu.usbmodem* port, found %s; pass --port" % (paths or "none"))
    return paths[0]


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--port", help="serial node; default: the only /dev/cu.usbmodem*")
    parser.add_argument("--cycles", type=int, default=40)
    parser.add_argument("--gap-ms", type=int, default=120, help="time between close and reopen (helper: ~120 ms)")
    parser.add_argument("--busy-close", action="store_true",
                        help="ask for sys.protocol.list right before close, so the device is still sending when the host closes")
    parser.add_argument("--keep-dtr", action="store_true", help="clear HUPCL so close does not drop DTR")
    parser.add_argument("--hello-tries", type=int, default=10)
    parser.add_argument("--stuck-limit", type=int, default=3, help="stop after this many consecutive failed cycles")
    args = parser.parse_args()
    path = args.port or find_port()
    print("port=%s gap_ms=%d busy_close=%s keep_dtr=%s" % (path, args.gap_ms, args.busy_close, args.keep_dtr))

    failures = consecutive = 0
    for cycle in range(1, args.cycles + 1):
        try:
            fd = open_port(path, args.keep_dtr)
        except OSError as error:
            print("cycle %d: open failed: %s" % (cycle, error))
            time.sleep(1)
            continue
        decoder = Decoder()
        stats = {"bytes": 0, "frames": {}, "debug": []}
        try:
            latency, hello = handshake(fd, decoder, stats, args.hello_tries)
            if hello is not None:
                consecutive = 0
                info = hello.get("ok", {})
                print("cycle %d: hello ok %.0f ms fw=%s mode=%s [%s]" % (
                    cycle, latency, info.get("fw"), info.get("mode"), modem_bits(fd)))
                if args.busy_close:
                    os.write(fd, control_request(2, "sys.protocol.list"))
                    time.sleep(0.002)
                else:
                    read_for(fd, decoder, 0.1, stats)
            else:
                failures += 1
                consecutive += 1
                before = stats["bytes"]
                probe_debug(fd, decoder, stats)
                frames = ", ".join("%s=%d" % (ADDRESS_NAMES.get(a, a), n) for a, n in sorted(stats["frames"].items()))
                print("cycle %d: HELLO NOT ANSWERED after %d tries [%s]; bytes during hello=%d, after debug probe=%d; "
                      "frames: %s; bad frames=%d" % (cycle, args.hello_tries, modem_bits(fd), before,
                                                     stats["bytes"] - before, frames or "none", decoder.bad))
                for line in stats["debug"][-6:]:
                    print("    debug: %s" % line)
        except EOFError as error:
            print("cycle %d: %s" % (cycle, error))
            os.close(fd)
            time.sleep(2)
            continue
        os.close(fd)
        if consecutive >= args.stuck_limit:
            print("STUCK: %d consecutive cycles without a hello reply; reopening does not recover the device" % consecutive)
            return 2
        time.sleep(args.gap_ms / 1000)
    print("done: %d/%d cycles without a hello reply" % (failures, args.cycles))
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())

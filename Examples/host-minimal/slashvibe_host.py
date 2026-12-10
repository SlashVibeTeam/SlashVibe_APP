"""Minimal codec for talking to SlashVibe Screen over USB.

Covers what a third-party host needs to get started: HDLC framing on the CDC
port, the CTL1 hello, binding a device session, a one-task snapshot, and
decoding key and joystick input. Byte layouts follow
SlashVibe_Screen docs/development/cross_device_protocol.md.

Pure Python, no dependencies, so it can be tested without hardware.
"""

from __future__ import annotations

import json
import struct
import zlib
from dataclasses import dataclass

VENDOR_ID = 0x303A
PRODUCT_ID = 0x40A2

FLAG = 0x7E
ESCAPE = 0x7D
CONTROL = 0x03
MAX_PAYLOAD = 2304

ADDRESS_DEVICE = 1
ADDRESS_CTL1 = 2
ADDRESS_DEBUG = 4
ADDRESS_MAINTENANCE = 5


def crc32(data: bytes) -> int:
    """Reflected CRC-32, the same as zlib."""
    return zlib.crc32(data) & 0xFFFFFFFF


# ---------------------------------------------------------------------------
# HDLC framing


def _escape(data: bytes) -> bytes:
    out = bytearray()
    for byte in data:
        if byte in (FLAG, ESCAPE):
            out += bytes((ESCAPE, byte ^ 0x20))
        else:
            out.append(byte)
    return bytes(out)


def encode_frame(address: int, payload: bytes) -> bytes:
    """Wrap a payload in one HDLC frame: flag, address, control, payload, FCS, flag."""
    if len(payload) > MAX_PAYLOAD:
        raise ValueError(f"payload is {len(payload)} B, limit is {MAX_PAYLOAD} B")
    body = bytes(((address << 1) | 1, CONTROL)) + payload
    body += struct.pack("<I", crc32(body))
    return bytes((FLAG,)) + _escape(body) + bytes((FLAG,))


class FrameDecoder:
    """Feed raw CDC bytes; get back (address, payload) for each valid frame.

    CDC may split or join frames anywhere, so bytes are buffered until the
    closing flag. Frames with a bad escape, control byte or FCS are dropped.
    """

    def __init__(self) -> None:
        self._buffer = bytearray()
        self._in_frame = False
        self._escaped = False
        self._bad = False

    def feed(self, data: bytes) -> list[tuple[int, bytes]]:
        frames = []
        for byte in data:
            if byte == FLAG:
                if self._in_frame and self._buffer and not self._bad and not self._escaped:
                    frame = self._finish(bytes(self._buffer))
                    if frame is not None:
                        frames.append(frame)
                self._buffer.clear()
                self._in_frame = True
                self._escaped = False
                self._bad = False
                continue
            if not self._in_frame:
                continue
            if self._escaped:
                self._buffer.append(byte ^ 0x20)
                self._escaped = False
            elif byte == ESCAPE:
                self._escaped = True
            else:
                self._buffer.append(byte)
            if len(self._buffer) > MAX_PAYLOAD + 6:
                self._bad = True
        return frames

    @staticmethod
    def _finish(body: bytes) -> tuple[int, bytes] | None:
        if len(body) < 6 or body[1] != CONTROL or not body[0] & 1:
            return None
        if struct.unpack("<I", body[-4:])[0] != crc32(body[:-4]):
            return None
        return body[0] >> 1, body[2:-4]


# ---------------------------------------------------------------------------
# Address 2: CTL1 JSON


def ctl1_request(request_id: int, method: str, args: dict | None = None, target: str = "ESP32P4") -> bytes:
    """One CTL1 request as an address-2 payload."""
    message = {"id": request_id, "target": target, "method": method, "args": args or {}}
    return json.dumps(message, separators=(",", ":")).encode()


def hello_request() -> bytes:
    return ctl1_request(1, "sys.protocol.hello")


# ---------------------------------------------------------------------------
# Address 1: device session


def bind_session(session_id: int) -> bytes:
    """`0x01`: open a device session with a nonzero ID."""
    if session_id == 0:
        raise ValueError("session ID must be nonzero")
    return struct.pack("<BQ", 0x01, session_id)


@dataclass
class SessionBound:
    session_id: int
    role: int
    task_capacity: int


@dataclass
class SnapshotAck:
    snapshot_id: int
    revision: int
    digest: int
    duplicate: bool


@dataclass
class SnapshotReject:
    snapshot_id: int
    reason: int  # 1 baseline, 2 invalid payload, 3 capacity, 4 digest


JOYSTICK = ("center", "left", "right", "up", "down")
INPUT_KINDS = ("change", "baseline", "invalidated")


@dataclass
class InputState:
    kind: str
    keys_down: list[int]  # KEY1-KEY4 currently held
    joystick: str
    new_presses: list[int]  # keys newly pressed in this report
    scroll: int  # 0 none, 1 up, 2 down
    sample_time: int


def _keys(bits: int) -> list[int]:
    return [key for key in range(1, 5) if bits & (1 << (key - 1))]


def parse_device_message(payload: bytes):
    """Decode the address-1 messages this example uses; other types return None."""
    if not payload:
        return None
    kind = payload[0]
    if kind == 0x02 and len(payload) >= 11:
        session_id, role, capacity = struct.unpack_from("<QBB", payload, 1)
        return SessionBound(session_id, role, capacity)
    if kind == 0x7E and len(payload) >= 18:
        snapshot_id, revision, digest, duplicate = struct.unpack_from("<QIIB", payload, 1)
        return SnapshotAck(snapshot_id, revision, digest, bool(duplicate))
    if kind == 0x7F and len(payload) >= 10:
        snapshot_id, reason = struct.unpack_from("<QB", payload, 1)
        return SnapshotReject(snapshot_id, reason)
    if kind == 0x19 and len(payload) >= 9:
        flags, physical, presses, scroll, sample_time = struct.unpack_from("<BBBBI", payload, 1)
        kind_index = flags & 0x03
        return InputState(
            kind=INPUT_KINDS[kind_index] if kind_index < 3 else f"unknown({kind_index})",
            keys_down=_keys(physical & 0x0F),
            joystick=JOYSTICK[(physical >> 4) & 0x07] if (physical >> 4) & 0x07 < 5 else "unknown",
            new_presses=_keys(presses & 0x0F),
            scroll=scroll,
            sample_time=sample_time,
        )
    return None


# ---------------------------------------------------------------------------
# Address 1: task snapshot (agent_monitor display mode)

STATES = {"idle": 0, "run": 1, "check": 2, "input": 3, "approve": 4, "error": 5, "unknown": 6}


@dataclass
class Task:
    task_id: int
    title: str
    progress: str = ""
    prompt: str = ""
    reply: str = ""
    state: str = "run"
    provider: int = 0  # 0 = unspecified (no icon)
    elapsed_seconds: int = 0
    revision: int = 1


def _field(field_id: int, data: bytes) -> bytes:
    return struct.pack("<BH", field_id, len(data)) + data


def _text(value: str, limit: int) -> bytes:
    data = value.replace("\0", "").encode()
    while len(data) > limit:  # cut on a UTF-8 character boundary
        value = value[:-1]
        data = value.replace("\0", "").encode()
    return data


def _task_record(task: Task) -> bytes:
    record = struct.pack("<QI", task.task_id, task.revision)
    record += _field(1, bytes((task.provider,)))
    record += _field(2, bytes((STATES[task.state],)))
    record += _field(3, struct.pack("<I", task.elapsed_seconds))
    record += _field(4, _text(task.title, 64))
    record += _field(5, _text(task.progress, 128))
    record += _field(6, _text(task.prompt, 160))
    record += _field(7, _text(task.reply, 4096))
    return record


def _operation(op: int, body: bytes) -> bytes:
    return struct.pack("<BI", op, len(body)) + body


def full_snapshot(snapshot_id: int, revision: int, tasks: list[Task], selected: int = 0) -> bytes:
    """A complete snapshot transaction (mode 0, base revision 0).

    Tasks are added in ascending ID order, then the display order and selection.
    The state digest covers the same operations, so a full snapshot's digest is
    CRC32 over its operation list.
    """
    ordered = sorted(tasks, key=lambda task: task.task_id)
    operations = b"".join(_operation(1, _task_record(task)) for task in ordered)
    operations += _operation(4, b"".join(struct.pack("<Q", task.task_id) for task in tasks))
    operations += _operation(5, struct.pack("<Q", selected))
    digest = crc32(operations)
    payload = struct.pack("<BBQIII", 6, 0, snapshot_id, 0, revision, digest) + operations
    return payload + struct.pack("<I", crc32(payload))


def snapshot_fragments(snapshot_id: int, transaction: bytes) -> list[bytes]:
    """Split a transaction into `0x18` payloads of 256 B (the last may be shorter)."""
    chunks = [transaction[i : i + 256] for i in range(0, len(transaction), 256)] or [b""]
    return [
        struct.pack("<BQHHI", 0x18, snapshot_id, index, len(chunks), len(transaction)) + chunk
        for index, chunk in enumerate(chunks)
    ]


# ---------------------------------------------------------------------------
# Vendor JPEG (streaming display mode)

JPEG_MAX = 327680


def jpeg_frame(jpeg: bytes, frame_id: int) -> bytes:
    """16-byte header plus one Baseline JPEG, already rotated to 480 x 800."""
    if not 1 <= len(jpeg) <= JPEG_MAX:
        raise ValueError(f"JPEG is {len(jpeg)} B, must be 1-{JPEG_MAX} B")
    size_and_id = (len(jpeg) << 10) | (frame_id & 0x3FF)
    return struct.pack("<HBBHHHHI", 0, 3, 0, 0, 0, 480, 800, size_and_id) + jpeg

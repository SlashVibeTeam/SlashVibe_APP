#!/usr/bin/env python3
"""Drive SlashVibe Screen without the SlashVibe app.

Steps: find the CDC port, send the CTL1 hello, bind a device session, show
one task card (or one JPEG in streaming mode), then print key and joystick
input until Ctrl+C.

Quit the SlashVibe app first: only one program can own the CDC port.
"""

from __future__ import annotations

import argparse
import json
import random
import sys
import time

import serial
from serial.tools import list_ports

import slashvibe_host as sv


def find_port() -> str:
    for port in list_ports.comports():
        if port.vid == sv.VENDOR_ID and port.pid == sv.PRODUCT_ID:
            return port.device
    sys.exit("No SlashVibe Screen found (USB 303A:40A2). Is it plugged in?")


class Link:
    """One CDC connection: write frames, read decoded frames."""

    def __init__(self, path: str) -> None:
        self.port = serial.Serial(path, 115200, timeout=0.05, exclusive=True)
        self.port.dtr = True
        self.port.rts = True
        self.port.reset_input_buffer()
        self.decoder = sv.FrameDecoder()
        self.frames: list[tuple[int, bytes]] = []
        self.next_id = 2  # hello always uses 1
        self.input_reports: list[sv.InputState] = []  # kept while waiting for replies

    def send(self, address: int, payload: bytes) -> None:
        self.port.write(sv.encode_frame(address, payload))

    def read(self, seconds: float):
        # One read can hold several frames; queue them so none are lost when
        # a caller stops after the frame it was waiting for.
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:
            if not self.frames:
                self.frames.extend(self.decoder.feed(self.port.read(4096)))
                continue
            yield self.frames.pop(0)

    def wait_for(self, seconds: float, match):
        for address, payload in self.read(seconds):
            result = match(address, payload)
            if result is not None:
                return result
            # The input baseline arrives right after binding; keep it for later.
            if address == sv.ADDRESS_DEVICE:
                message = sv.parse_device_message(payload)
                if isinstance(message, sv.InputState):
                    self.input_reports.append(message)
        return None

    def ctl1(self, method: str, args: dict | None = None, timeout: float = 3.0) -> dict:
        request_id = self.next_id
        self.next_id += 1
        self.send(sv.ADDRESS_CTL1, sv.ctl1_request(request_id, method, args))

        def reply(address, payload):
            if address == sv.ADDRESS_CTL1:
                message = json.loads(payload)
                if message.get("id") == request_id:
                    return message
            return None

        message = self.wait_for(timeout, reply)
        if message is None:
            sys.exit(f"No reply to {method}")
        return message


def hello(link: Link) -> dict:
    # CDC enumerates before the firmware's handlers are ready, so resend the
    # same hello every 500 ms until a reply arrives.
    for _ in range(10):
        link.send(sv.ADDRESS_CTL1, sv.hello_request())
        reply = link.wait_for(
            0.5,
            lambda a, p: json.loads(p) if a == sv.ADDRESS_CTL1 and json.loads(p).get("id") == 1 else None,
        )
        if reply:
            return reply
    sys.exit("Screen did not answer sys.protocol.hello")


def bind(link: Link) -> sv.SessionBound:
    session_id = random.getrandbits(64) or 1
    for _ in range(10):
        link.send(sv.ADDRESS_DEVICE, sv.bind_session(session_id))
        bound = link.wait_for(
            0.5,
            lambda a, p: m
            if a == sv.ADDRESS_DEVICE
            and isinstance(m := sv.parse_device_message(p), sv.SessionBound)
            and m.session_id == session_id
            else None,
        )
        if bound:
            return bound
    sys.exit("Screen did not confirm the device session")


def show_task(link: Link, title: str) -> None:
    snapshot_id = 1
    task = sv.Task(task_id=1, title=title, progress="Hello from host_minimal.py", state="run")
    transaction = sv.full_snapshot(snapshot_id, revision=1, tasks=[task], selected=1)
    for fragment in sv.snapshot_fragments(snapshot_id, transaction):
        link.send(sv.ADDRESS_DEVICE, fragment)
    result = link.wait_for(
        3.0,
        lambda a, p: m
        if a == sv.ADDRESS_DEVICE and isinstance(m := sv.parse_device_message(p), (sv.SnapshotAck, sv.SnapshotReject))
        else None,
    )
    print(f"snapshot result: {result}")


def show_jpeg(link: Link, path: str) -> None:
    import usb.core  # pyusb, needs libusb

    reply = link.ctl1("display.mode.set", {"mode": "streaming"})
    print(f"display.mode.set: {reply}")
    device = usb.core.find(idVendor=sv.VENDOR_ID, idProduct=sv.PRODUCT_ID)
    if device is None:
        sys.exit("Vendor interface not found")
    with open(path, "rb") as file:
        frame = sv.jpeg_frame(file.read(), frame_id=1)
    device.write(0x04, frame, timeout=2000)  # interface 5, bulk OUT 0x04
    print("JPEG sent. The Screen stays in streaming mode until you switch back.")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--port", help="CDC path; found by USB ID when omitted")
    parser.add_argument("--title", default="Hello, SlashVibe", help="task card title")
    parser.add_argument("--jpeg", help="show this 480x800 Baseline JPEG instead of a task card")
    args = parser.parse_args()

    link = Link(args.port or find_port())
    reply = hello(link)
    print(f"hello: {reply.get('ok', reply)}")
    bound = bind(link)
    print(f"session bound: role={bound.role} task capacity={bound.task_capacity}")

    if args.jpeg:
        show_jpeg(link, args.jpeg)
    else:
        reply = link.ctl1("display.mode.set", {"mode": "agent_monitor"})
        print(f"display.mode.set: {reply.get('ok', reply)}")
        show_task(link, args.title)

    print("Press keys or move the joystick. Ctrl+C to quit.")
    for message in link.input_reports:
        print(message)
    try:
        for address, payload in link.read(float("inf")):
            message = sv.parse_device_message(payload) if address == sv.ADDRESS_DEVICE else None
            if isinstance(message, sv.InputState):
                print(message)
    except KeyboardInterrupt:
        pass
    finally:
        if args.jpeg:
            link.ctl1("display.mode.set", {"mode": "agent_monitor"})


if __name__ == "__main__":
    main()

"""Check the codec against the shared protocol vectors (no hardware needed).

Run from this directory: python3 -m unittest -v
"""

import json
import pathlib
import unittest

import slashvibe_host as sv

FIXTURES = pathlib.Path(__file__).resolve().parents[2] / "Tests" / "Fixtures" / "DeviceProtocols"


def vectors():
    for name in ("usb-pw-hdlc-v1-vectors.json", "usb-pw-hdlc-v1-screen-v6-vectors.json"):
        yield from json.loads((FIXTURES / name).read_text())


def by_name(name):
    return next(vector for vector in vectors() if vector["name"] == name)


class FramingTests(unittest.TestCase):
    def test_every_shared_vector_decodes_or_drops(self):
        for vector in vectors():
            with self.subTest(vector["name"]):
                frames = sv.FrameDecoder().feed(bytes.fromhex(vector["wire_hex"]))
                if vector["deliver"]:
                    self.assertEqual(frames, [(vector["address"], bytes.fromhex(vector["payload_hex"]))])
                else:
                    self.assertEqual(frames, [])

    def test_every_deliverable_vector_encodes_byte_for_byte(self):
        for vector in vectors():
            if vector["deliver"]:
                with self.subTest(vector["name"]):
                    frame = sv.encode_frame(vector["address"], bytes.fromhex(vector["payload_hex"]))
                    self.assertEqual(frame.hex(), vector["wire_hex"])

    def test_frames_split_at_every_byte(self):
        wire = bytes.fromhex(by_name("snapshot_full_task42")["wire_hex"])
        decoder = sv.FrameDecoder()
        frames = [frame for byte in wire for frame in decoder.feed(bytes((byte,)))]
        self.assertEqual(len(frames), 1)

    def test_screen_reference_examples(self):
        # The "Wire examples" table in SlashVibe_Screen cross_device_protocol.md.
        examples = [
            (1, "3301010000", "7e030333010100004978ef757e"),
            (1, "2a01012a000000", "7e03032a01012a00000015fc75037e"),
            (5, "01010001000000", "7e0b0301010001000000e432443f7e"),
        ]
        for address, payload, wire in examples:
            self.assertEqual(sv.encode_frame(address, bytes.fromhex(payload)).hex(), wire)


class MessageTests(unittest.TestCase):
    def test_hello_matches_the_documented_request(self):
        self.assertEqual(
            sv.hello_request(), b'{"id":1,"target":"ESP32P4","method":"sys.protocol.hello","args":{}}'
        )

    def test_ctl1_request_matches_battery_vector(self):
        payload = sv.ctl1_request(7, "status.battery.read", target="TX")
        self.assertEqual(payload.hex(), by_name("ctl1_read_battery")["payload_hex"])

    def test_bind_session(self):
        self.assertEqual(sv.bind_session(0x0102030405060708).hex(), "010807060504030201")
        reply = bytes.fromhex("02080706050403020101" + "08")
        self.assertEqual(sv.parse_device_message(reply), sv.SessionBound(0x0102030405060708, 1, 8))

    def test_full_snapshot_matches_vector(self):
        # One Claude Code task, ID 42, "任务", running for 12 s, selected.
        task = sv.Task(task_id=42, title="任务", state="run", provider=1, elapsed_seconds=12)
        transaction = sv.full_snapshot(1, revision=1, tasks=[task], selected=42)
        fragments = sv.snapshot_fragments(1, transaction)
        self.assertEqual([f.hex() for f in fragments], [by_name("snapshot_full_task42")["payload_hex"]])

    def test_snapshot_ack(self):
        ack = sv.parse_device_message(bytes.fromhex(by_name("snapshot_full_ack")["payload_hex"]))
        self.assertEqual(ack, sv.SnapshotAck(snapshot_id=1, revision=1, digest=0x16C641D6, duplicate=False))

    def test_long_snapshot_fragments_are_256_bytes(self):
        task = sv.Task(task_id=1, title="t", reply="x" * 1000)
        fragments = sv.snapshot_fragments(9, sv.full_snapshot(9, 1, [task]))
        self.assertGreater(len(fragments), 1)
        self.assertTrue(all(len(f) == 17 + 256 for f in fragments[:-1]))

    def test_input_key1_and_scroll(self):
        state = sv.parse_device_message(bytes.fromhex(by_name("input_key1_and_scroll_two_targets")["payload_hex"]))
        self.assertEqual(state.kind, "change")
        self.assertEqual(state.keys_down, [1])
        self.assertEqual(state.joystick, "up")
        self.assertEqual(state.new_presses, [1])
        self.assertEqual(state.scroll, 1)

    def test_input_baseline_without_targets(self):
        # Captured from a Screen V6 (firmware 0.3.193) right after binding.
        state = sv.parse_device_message(bytes.fromhex("1901000000ccdd0000"))
        self.assertEqual(state.kind, "baseline")
        self.assertEqual(state.keys_down, [])
        self.assertEqual(state.joystick, "center")

    def test_jpeg_header(self):
        frame = sv.jpeg_frame(b"\xff\xd8\xff\xd9", frame_id=5)
        self.assertEqual(frame[:16].hex(), "0000030000000000e001200305100000")


if __name__ == "__main__":
    unittest.main()

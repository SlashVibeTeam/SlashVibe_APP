"""Offline checks of the python-counter example: the counter, the protocol rules of one
connection, and main.py run as a real process against a local stand-in for the app.

    python3 -m unittest discover -s Examples/device-plugins/tests -v

Not part of the App test suite: the examples are samples, not App contracts.
"""

import ast
import base64
import glob
import hashlib
import itertools
import json
import os
import queue
import signal
import socket
import subprocess
import sys
import threading
import time
import types
import unittest
from unittest import mock

PLUGIN = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "python-counter")
sys.path.insert(0, PLUGIN)
# Keeps __pycache__ out of the folder that a user imports into the app.
sys.dont_write_bytecode = True

import main  # noqa: E402
import pluginlink  # noqa: E402

TOKEN = "test-token"
TIMEOUT = 5.0
STOP_BUDGET = 2.0
# Ctrl+Break reaches a child only if it leads its own process group.
CREATION_FLAGS = getattr(subprocess, "CREATE_NEW_PROCESS_GROUP", 0)


def shown(tree):
    """The count and the selected row that a tree puts on the screen."""
    header, steps, _hints = tree["children"]
    return header["children"][1]["value"], steps["selected"]


class CounterTests(unittest.TestCase):
    def setUp(self):
        self.counter = main.Counter()

    def press(self, *keys):
        for key in keys:
            self.counter.press(key)
        return shown(self.counter.view())

    def test_key1_adds_and_key2_subtracts_the_selected_step(self):
        self.assertEqual(self.press("KEY1", "KEY1"), (2, 0))
        self.assertEqual(self.press("DOWN", "KEY2"), (-3, 1))

    def test_the_selection_stops_at_both_ends_instead_of_wrapping(self):
        self.assertEqual(self.press("UP"), (0, 0))
        self.assertEqual(self.press("DOWN", "DOWN", "DOWN"), (0, 2))
        self.assertEqual(self.press("KEY1", "UP"), (10, 1))

    def test_other_keys_change_nothing(self):
        self.assertEqual(self.press("DOWN", "KEY3", "LEFT", "RIGHT"), (0, 1))

    def test_the_screen_starts_with_the_title_the_count_the_three_steps_and_the_key_hints(self):
        # The whole tree: an unknown type makes the app reject it, a misspelled field is ignored.
        self.assertEqual(self.counter.view(), {"type": "stack", "axis": "vertical", "spacing": 12, "children": [
            {"type": "stack", "axis": "horizontal", "spacing": 32, "children": [
                {"type": "text", "text": "Python Counter", "style": "title"},
                {"type": "stat", "value": 0, "label": "count"},
            ]},
            {"type": "list", "selected": 0,
             "items": [{"title": "Step 1"}, {"title": "Step 5"}, {"title": "Step 10"}]},
            {"type": "hints", "items": [{"key": "KEY1", "label": "Add"}, {"key": "KEY2", "label": "Subtract"}]},
        ]})


class LinkTests(unittest.TestCase):
    def setUp(self):
        self.sent = []
        self.counter = main.Counter()
        self.link = pluginlink.Link(self.sent.append, self.counter.view, self.counter.press)
        printed = mock.patch("builtins.print")
        printed.start()
        self.addCleanup(printed.stop)

    def receive(self, now, op, **fields):
        self.link.receive(dict(fields, op=op), now)
        self.link.tick(now)

    def connect(self, capabilities=("display", "view")):
        self.receive(0, "helloAck", capabilities=capabilities)

    def run_clock(self, start, end, answer=None):
        """Ticks each half second after start up to end; returns when each op was sent."""
        times = []
        for half_seconds in range(int(start * 2) + 1, int(end * 2) + 1):
            now, before = half_seconds / 2, len(self.sent)
            self.link.tick(now)
            for message in self.sent[before:]:
                times.append((now, message["op"]))
                if answer and message["op"] == "displayStart":
                    self.receive(now, "displayStartDenied", reason=answer)
        return times

    def ops(self):
        return [message["op"] for message in self.sent]

    def asked_at(self, times):
        return [now for now, op in times if op == "displayStart"]

    def test_ready_is_the_first_reply_and_the_screen_is_asked_for_next(self):
        self.connect()
        self.assertEqual(self.ops(), ["ready", "displayStart"])

    def test_an_app_without_the_display_or_view_capability_is_never_asked_for_the_screen(self):
        for capabilities in (None, [], ["display"], ["view"]):
            with self.subTest(capabilities=capabilities):
                self.setUp()
                self.connect(capabilities)
                self.receive(1, "displayAvailable")
                self.run_clock(1, 100)
                self.assertEqual(self.ops(), ["ready"])

    def test_after_each_denial_the_next_request_waits_longer_up_to_30_seconds(self):
        self.connect()
        now = 0
        for wait in (2, 4, 8, 16, 30, 30):
            now += 1  # the answer takes a moment
            self.receive(now, "displayStartDenied", reason="busy")
            self.assertEqual(self.run_clock(now, now + wait), [(now + wait, "displayStart")])
            now += wait

    def test_a_request_that_gets_no_answer_is_repeated_only_after_10_seconds(self):
        self.connect()
        self.assertEqual(self.asked_at(self.run_clock(0, 30)), [10, 20, 30])

    def test_a_screen_lost_to_a_refused_repeat_request_is_asked_for_again(self):
        self.connect()
        self.receive(0, "displayStarted")
        self.receive(5, "displayStartDenied", reason="busy")
        self.assertEqual(self.run_clock(5, 7), [(7, "displayStart")])

    def test_display_available_asks_at_once_and_restarts_the_delay(self):
        self.connect()
        self.receive(0, "displayStartDenied", reason="busy")
        self.run_clock(0, 30, answer="busy")
        self.sent.clear()
        self.receive(31, "displayAvailable")
        self.assertEqual(self.ops(), ["displayStart"])
        self.receive(31, "displayStartDenied", reason="busy")
        self.assertEqual(self.run_clock(31, 33), [(33, "displayStart")])

    def test_display_available_sends_no_second_request_before_the_first_is_answered(self):
        self.connect()
        self.sent.clear()
        self.receive(1, "displayAvailable")
        self.assertEqual(self.sent, [])
        self.receive(2, "displayStarted")
        self.sent.clear()
        self.receive(2.5, "displayAvailable")
        self.assertEqual(self.sent, [])

    def test_after_the_user_switches_away_nothing_is_asked_until_the_screen_is_available(self):
        self.connect()
        self.receive(0, "displayStarted")
        self.sent.clear()
        self.receive(1, "displayStopped", reason="switched")
        self.assertEqual(self.run_clock(1, 100), [])
        self.receive(101, "displayAvailable")
        self.assertEqual(self.ops(), ["displayStart"])

    def test_a_screen_lost_with_the_device_is_asked_for_again_less_and_less_often(self):
        self.connect()
        self.receive(0, "displayStartDenied", reason="busy")
        self.run_clock(0, 2)
        self.receive(2, "displayStarted")
        self.receive(10, "displayStopped", reason="deviceUnavailable")
        self.assertEqual(self.run_clock(10, 12), [(12, "displayStart")])
        self.receive(12, "displayStartDenied", reason="deviceUnavailable")
        self.assertEqual(self.run_clock(12, 16), [(16, "displayStart")])

    def test_the_tree_is_resent_every_second_while_visible_and_never_after(self):
        self.connect()
        self.sent.clear()
        self.receive(10, "displayStarted")
        self.assertEqual(self.ops(), ["displayView"])
        self.assertEqual(self.run_clock(10, 13), [(11, "displayView"), (12, "displayView"), (13, "displayView")])
        self.sent.clear()
        self.receive(13.5, "displayStopped", reason="switched")
        self.receive(14, "keyState", key=1, pressed=False)
        self.assertEqual(self.run_clock(14, 20), [])
        self.assertEqual(self.sent, [])

    def test_a_key_counts_once_when_it_is_released(self):
        self.connect()
        self.receive(0, "displayStarted")
        self.receive(0.1, "keyState", key=1, pressed=True)
        self.assertEqual(self.counter.count, 0)
        self.receive(0.2, "keyState", key=1, pressed=False)
        self.assertEqual(shown(self.sent[-1]["tree"]), (1, 0))

    def test_a_joystick_direction_moves_the_selection_and_the_return_to_center_does_not(self):
        self.connect()
        self.receive(0, "displayStarted")
        for fields in ({"direction": "down"}, {"direction": "center"}, {"reset": True}):
            self.receive(0.1, "joystickState", **fields)
        self.assertEqual(shown(self.sent[-1]["tree"]), (0, 1))

    def test_every_ping_gets_one_pong(self):
        self.connect()
        self.sent.clear()
        self.receive(1, "ping")
        self.receive(6, "ping")
        self.assertEqual(self.ops().count("pong"), 2)

    def test_a_file_error_in_the_plugins_own_code_is_not_taken_for_a_lost_connection(self):
        def fail(key):
            raise FileNotFoundError(key)

        link = pluginlink.Link(self.sent.append, self.counter.view, fail)
        with self.assertRaises(RuntimeError):
            link.receive({"op": "keyState", "key": 1, "pressed": False}, 0)


class Stop(Exception):
    """Ends an endless loop of the client from the outside."""


class SilenceTests(unittest.TestCase):
    def setUp(self):
        self.socket, self.app = socket.socketpair()
        self.addCleanup(self.socket.close)
        self.addCleanup(self.app.close)
        # Each reading of this clock is one second later than the last and takes no real time.
        clock = types.SimpleNamespace(monotonic=itertools.count().__next__)
        for patcher in (mock.patch.object(pluginlink, "time", clock),
                        mock.patch.object(pluginlink, "WAIT_SLICE", 0)):
            patcher.start()
            self.addCleanup(patcher.stop)

    def serve(self, tick):
        """Runs the loop on a connection that yields one message for each byte from the app."""
        connection = types.SimpleNamespace(socket=self.socket, receive=lambda: [self.socket.recv(1)])
        link = types.SimpleNamespace(tick=tick, receive=lambda message, now: None)
        pluginlink.serve(connection, link)

    def test_an_app_that_falls_silent_is_given_up_but_not_within_two_pings(self):
        ticks = []

        def tick(now):
            self.assertLess(now, 60, "still waiting after a minute of silence")
            ticks.append(now)

        with self.assertRaises(ConnectionError):
            self.serve(tick)
        # The app pings every 5 s.
        self.assertGreaterEqual(ticks[-1], 10)

    def test_an_app_that_keeps_pinging_is_not_given_up(self):
        ping_at = 5

        def tick(now):
            nonlocal ping_at
            if now >= 60:
                raise Stop
            if now >= ping_at:
                self.app.send(b"p")
                ping_at += 5

        with self.assertRaises(Stop):
            self.serve(tick)


class RunTests(unittest.TestCase):
    """What run() does around the connection, with no signal handler installed for real."""

    def setUp(self):
        self.handlers = {}
        # A signal module that has SIGBREAK, as the one on Windows does.
        signals = types.SimpleNamespace(SIGTERM=15, SIGINT=2, SIGBREAK=21, signal=self.handlers.__setitem__)
        for patcher in (
                mock.patch.object(pluginlink, "signal", signals),
                mock.patch.object(pluginlink, "sys", mock.Mock(exit=sys.exit)),
                mock.patch.dict(os.environ, SLASHVIBE_PLUGIN_WS_URL="ws://127.0.0.1:1/",
                                SLASHVIBE_PLUGIN_TOKEN=TOKEN),
                mock.patch("builtins.print")):
            patcher.start()
            self.addCleanup(patcher.stop)

    def test_every_stop_signal_including_ctrl_break_ends_the_process_with_status_0(self):
        with mock.patch.object(pluginlink, "WebSocket", side_effect=Stop), self.assertRaises(Stop):
            pluginlink.run(None, None)
        self.assertEqual(sorted(self.handlers), [2, 15, 21])
        for number, handler in self.handlers.items():
            with self.subTest(signal=number), self.assertRaises(SystemExit) as raised:
                handler(number, None)
            self.assertEqual(raised.exception.code, 0)

    def test_reconnecting_waits_longer_each_time_and_starts_over_after_a_ready_connection(self):
        # Seven refused attempts, one connection that becomes ready and drops, one more refusal.
        attempts = [ConnectionRefusedError()] * 7 + [mock.Mock(), ConnectionRefusedError()]

        def serve(connection, link):
            link.receive({"op": "helloAck"}, 0)
            raise ConnectionError("the connection dropped")

        with mock.patch.object(pluginlink, "WebSocket", side_effect=attempts), \
                mock.patch.object(pluginlink, "serve", serve), \
                mock.patch.object(pluginlink, "_pause", side_effect=[None] * 8 + [Stop]) as pause, \
                self.assertRaises(Stop):
            pluginlink.run(None, None)
        self.assertEqual([call.args[0] for call in pause.call_args_list], [1, 2, 4, 8, 16, 30, 30, 1, 2])

    def test_protocol_violations_count_only_when_they_are_in_a_row(self):
        # How each ready connection ends: an "error" from the app with this code, or a plain drop.
        endings = ["invalidMessage", "invalidMessage", None, "invalidMessage"]

        def serve(connection, link):
            link.receive({"op": "helloAck"}, 0)
            if not endings:
                raise Stop  # a fifth connection: the process is still running
            code = endings.pop(0)
            if code:
                link.receive({"op": "error", "code": code}, 0)
            raise ConnectionError("the connection dropped")

        with mock.patch.object(pluginlink, "WebSocket"), \
                mock.patch.object(pluginlink, "serve", serve), \
                mock.patch.object(pluginlink, "_pause"), \
                self.assertRaises(Stop):
            pluginlink.run(None, None)

    def test_a_long_pause_never_sleeps_so_long_that_ctrl_break_has_to_wait(self):
        now, slept = [0.0], []

        def sleep(seconds):
            slept.append(seconds)
            now[0] += seconds

        clock = types.SimpleNamespace(monotonic=lambda: now[0], sleep=sleep)
        with mock.patch.object(pluginlink, "time", clock):
            pluginlink._pause(30)
        self.assertGreaterEqual(now[0], 30)
        self.assertLessEqual(max(slept), 0.2)


def frame(message, opcode=0x1, final=True):
    """One unmasked frame, as a server sends it."""
    payload = message if isinstance(message, bytes) else json.dumps(message).encode("utf-8")
    first = opcode | (0x80 if final else 0)
    if len(payload) < 126:
        return bytes([first, len(payload)]) + payload
    if len(payload) < 0x10000:
        return bytes([first, 126]) + len(payload).to_bytes(2, "big") + payload
    return bytes([first, 127]) + len(payload).to_bytes(8, "big") + payload


HELLO = {"op": "hello", "protocolVersion": 1, "token": TOKEN}
HELLO_ACK = {"op": "helloAck", "protocolVersion": 1,
             "capabilities": ["display", "input", "mic", "speaker", "page", "view"],
             "padding": "x" * 200}
CLOSE = frame(b"", opcode=0x8)


class Peer:
    """Stands in for the app, one connection at a time. It frames on its own, so that the
    plugin's client is not checked against itself."""

    def __init__(self):
        self.listener = socket.socket()
        self.listener.bind(("127.0.0.1", 0))
        self.listener.listen()
        self.listener.settimeout(TIMEOUT)
        self.url = "ws://127.0.0.1:%d/" % self.listener.getsockname()[1]
        self.connection = self.stream = None

    def accept(self):
        """Takes the next connection, completes the upgrade and returns the first message."""
        self.drop()
        self.connection, _ = self.listener.accept()
        self.connection.settimeout(TIMEOUT)
        self.connection.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        self.stream = self.connection.makefile("rb")
        fields = {}
        for line in iter(self.stream.readline, b"\r\n"):
            if not line:
                raise AssertionError("the plugin closed the connection during the handshake")
            name, _, value = line.decode("ascii").partition(":")
            fields[name.lower()] = value.strip()
        digest = hashlib.sha1((fields["sec-websocket-key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode())
        self.send(("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                   "Sec-WebSocket-Accept: %s\r\n\r\n" % base64.b64encode(digest.digest()).decode()).encode())
        return self.receive()

    def send(self, data):
        self.connection.sendall(data)

    def send_in_pieces(self, data):
        for piece in (data[:1], data[1:3], data[3:20], data[20:]):
            self.send(piece)
            time.sleep(0.02)

    def receive(self):
        first, second = self.stream.read(2)
        if first != 0x81 or not second & 0x80:
            raise AssertionError("not a masked text frame: %02x %02x" % (first, second))
        size = second & 0x7F
        if size >= 126:
            size = int.from_bytes(self.stream.read(2 if size == 126 else 8), "big")
        mask = self.stream.read(4)
        payload = self.stream.read(size)
        return json.loads(bytes(byte ^ mask[index % 4] for index, byte in enumerate(payload)))

    def receive_until(self, wanted):
        """Skips the repeated trees and requests that the plugin sends on its own."""
        for _ in range(10):
            message = self.receive()
            if wanted(message):
                return message
        raise AssertionError("the plugin never sent the expected message")

    def drop(self):
        if self.connection:
            self.stream.close()
            self.connection.close()
            self.connection = self.stream = None

    def close(self):
        self.drop()
        self.listener.close()


class Plugin:
    """main.py as a child process, started the way the app starts it."""

    def __init__(self, environment):
        self.process = subprocess.Popen(
            [sys.executable, "main.py"], cwd=PLUGIN, env=environment, stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, creationflags=CREATION_FLAGS)
        self.lines = queue.Queue()
        self.reader = threading.Thread(target=self.read, daemon=True)
        self.reader.start()

    def read(self):
        for line in self.process.stdout:
            self.lines.put(line.decode("utf-8", "replace"))

    def wait_for_line(self, text):
        seen = []
        while True:
            try:
                seen.append(self.lines.get(timeout=TIMEOUT))
            except queue.Empty:
                raise AssertionError("no line with %r in the output: %r" % (text, seen))
            if text in seen[-1]:
                return

    def exit_status(self, timeout=STOP_BUDGET):
        return self.process.wait(timeout)

    def send_stop_signal(self):
        self.process.send_signal(signal.CTRL_BREAK_EVENT if os.name == "nt" else signal.SIGTERM)

    def close(self):
        if self.process.poll() is None:
            self.process.kill()
        self.process.wait(TIMEOUT)
        self.reader.join(TIMEOUT)
        self.process.stdout.close()


class ProcessTests(unittest.TestCase):
    def setUp(self):
        self.peer = Peer()
        self.addCleanup(self.peer.close)

    def start(self, url=None, without=()):
        environment = dict(os.environ, PYTHONDONTWRITEBYTECODE="1", SLASHVIBE_PLUGIN_TOKEN=TOKEN,
                           SLASHVIBE_PLUGIN_WS_URL=url or self.peer.url)
        # Inherited, it would hide a plugin that does not set up line buffering itself.
        environment.pop("PYTHONUNBUFFERED", None)
        for name in without:
            del environment[name]
        plugin = Plugin(environment)
        self.addCleanup(plugin.close)
        return plugin

    def connect(self):
        """Starts the plugin and answers its handshake."""
        plugin = self.start()
        self.assertEqual(self.peer.accept(), HELLO)
        self.peer.send(frame(HELLO_ACK))
        self.assertEqual(self.peer.receive(), {"op": "ready"})
        return plugin

    def test_keys_reach_the_screen_however_the_frames_are_packed(self):
        self.start()
        self.assertEqual(self.peer.accept(), HELLO)
        self.peer.send_in_pieces(frame(HELLO_ACK))
        self.assertEqual(self.peer.receive(), {"op": "ready"})
        self.assertEqual(self.peer.receive(), {"op": "displayStart"})

        key = {"op": "keyState", "key": 1, "sequence": 1, "eventTimeMs": 1, "generation": 1}
        self.peer.send(frame({"op": "displayStarted"}) + frame(dict(key, pressed=True)))
        self.assertEqual(shown(self.peer.receive()["tree"]), (0, 0))
        self.peer.send(frame(dict(key, pressed=False)))
        after = self.peer.receive_until(lambda message: shown(message["tree"]) != (0, 0))
        self.assertEqual(shown(after["tree"]), (1, 0))

        down = json.dumps({"op": "joystickState", "direction": "down"}).encode()
        self.peer.send(frame(down[:10], final=False) + frame(b"", opcode=0x9) + frame(down[10:], opcode=0x0))
        self.peer.receive_until(lambda message: shown(message["tree"]) == (1, 1))

        self.peer.send(frame({"op": "fromANewerApp", "padding": "x" * 70000}) + frame({"op": "ping"}))
        self.peer.receive_until(lambda message: message == {"op": "pong"})

    def test_an_unchanged_screen_is_sent_again_before_the_device_hides_it(self):
        self.connect()
        self.assertEqual(self.peer.receive(), {"op": "displayStart"})
        self.peer.send(frame({"op": "displayStarted"}))
        self.assertEqual(self.peer.receive()["op"], "displayView")
        drawn_at = time.monotonic()
        self.assertEqual(self.peer.receive()["op"], "displayView")
        # The device hides a picture 2 s after the last one.
        self.assertLess(time.monotonic() - drawn_at, 1.8)

    def test_it_says_hello_again_after_the_connection_drops(self):
        self.connect()
        self.peer.drop()
        self.assertEqual(self.peer.accept(), HELLO)

    def test_the_apps_errors_are_printed_and_the_third_refusal_in_a_row_ends_the_process(self):
        plugin = self.start()
        for attempt in (1, 2, 3):
            self.assertEqual(self.peer.accept(), HELLO)
            error = {"op": "error", "code": "invalidMessage", "message": "refusal %d" % attempt}
            self.peer.send(frame(HELLO_ACK) + frame(error) + CLOSE)
            plugin.wait_for_line("refusal %d" % attempt)
        self.assertEqual(plugin.exit_status(), 1)

    def test_a_refused_token_or_protocol_version_ends_the_process_with_status_1(self):
        for code in ("unauthorized", "unsupportedVersion"):
            with self.subTest(code=code):
                plugin = self.start()
                self.peer.accept()
                self.peer.send(frame({"op": "error", "code": code, "message": "refused"}) + CLOSE)
                self.assertEqual(plugin.exit_status(), 1)

    def test_shutdown_ends_the_process_with_status_0_in_time(self):
        plugin = self.connect()
        self.peer.send(frame({"op": "shutdown"}))
        self.assertEqual(plugin.exit_status(), 0)

    def test_the_stop_signal_ends_a_connected_plugin_with_status_0_in_time(self):
        plugin = self.connect()
        plugin.send_stop_signal()
        self.assertEqual(plugin.exit_status(), 0)

    def test_the_stop_signal_ends_a_reconnecting_plugin_with_status_0_in_time(self):
        # A port that is taken but not listening: every connection attempt fails.
        unreachable = socket.socket()
        self.addCleanup(unreachable.close)
        unreachable.bind(("127.0.0.1", 0))
        plugin = self.start(url="ws://127.0.0.1:%d/" % unreachable.getsockname()[1])
        plugin.wait_for_line("next attempt")
        plugin.send_stop_signal()
        self.assertEqual(plugin.exit_status(), 0)

    def test_started_outside_the_app_it_says_what_is_missing_and_fails(self):
        plugin = self.start(without=("SLASHVIBE_PLUGIN_WS_URL", "SLASHVIBE_PLUGIN_TOKEN"))
        plugin.wait_for_line("SLASHVIBE_PLUGIN_WS_URL")
        self.assertNotEqual(plugin.exit_status(TIMEOUT), 0)


class SourceTests(unittest.TestCase):
    def test_every_file_of_the_example_parses_as_python_3_9(self):
        paths = glob.glob(os.path.join(PLUGIN, "*.py"))
        self.assertTrue(paths)
        for path in paths:
            with self.subTest(path=os.path.basename(path)), open(path, encoding="utf-8") as source:
                ast.parse(source.read(), feature_version=(3, 9))


if __name__ == "__main__":
    unittest.main()

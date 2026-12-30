"""A PluginLink v1 client for a plugin that shows a component tree and reads the keys.

The messages are specified in sdk/docs/protocol.md, the duties of a client in
sdk/docs/implementing.md. One thread: a single select loop reads the socket and keeps time.
"""

import base64
import hashlib
import json
import os
import select
import signal
import socket
import struct
import sys
import time
import urllib.parse

# RFC 6455 section 1.3: the server proves the upgrade by hashing the client key with this.
HANDSHAKE_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
SOCKET_TIMEOUT = 1.0
# On Windows, Python runs a Ctrl+Break handler only after a blocking call returns. No select
# or sleep is longer than this, so that a stop signal never has to wait.
WAIT_SLICE = 0.2
# The app pings every 5 s (sdk/docs/protocol.md, section "Heartbeat").
SILENCE_LIMIT = 15.0
FIRST_ASK_DELAY, LONGEST_ASK_DELAY = 2.0, 30.0
# A displayStart sent while one is unanswered is handled after the grant, as a re-authorization
# that reopens the device session. A request the app drops (a device going away) is repeated late.
UNANSWERED_ASK_DELAY = 10.0
FIRST_RECONNECT_DELAY, LONGEST_RECONNECT_DELAY = 1, 30
VIOLATIONS_BEFORE_EXIT = 3


class WebSocket:
    """The part of RFC 6455 that PluginLink uses, on a blocking socket with a timeout."""

    def __init__(self, url):
        address = urllib.parse.urlsplit(url)
        self.socket = socket.create_connection((address.hostname, address.port), SOCKET_TIMEOUT)
        self._received = bytearray()
        self._fragments = None  # a text message whose last fragment is still to come
        try:
            self._upgrade(address.netloc)
        except BaseException:
            self.socket.close()
            raise

    def _upgrade(self, host):
        key = base64.b64encode(os.urandom(16)).decode("ascii")
        request = ("GET / HTTP/1.1\r\nHost: %s\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                   "Sec-WebSocket-Key: %s\r\nSec-WebSocket-Version: 13\r\n\r\n" % (host, key))
        self.socket.sendall(request.encode("ascii"))
        while b"\r\n\r\n" not in self._received:
            chunk = self.socket.recv(4096)
            if not chunk:
                raise ConnectionError("the app closed the connection during the handshake")
            self._received += chunk
        # What follows the header already belongs to the first frames.
        header, _, self._received = self._received.partition(b"\r\n\r\n")
        status, *lines = header.decode("latin-1").split("\r\n")
        fields = {name.strip().lower(): value.strip()
                  for name, _, value in (line.partition(":") for line in lines)}
        digest = hashlib.sha1((key + HANDSHAKE_GUID).encode("ascii")).digest()
        accept = base64.b64encode(digest).decode("ascii")
        if status.split()[1:2] != ["101"] or fields.get("sec-websocket-accept") != accept:
            raise ConnectionError("the WebSocket handshake failed: %s" % status)

    def send(self, message):
        payload = json.dumps(message).encode("utf-8")
        size = len(payload)
        # 0x81: a whole text message. 0x80: masked, as every client frame must be
        # (RFC 6455 section 5.1).
        if size < 126:
            header = struct.pack("!BB", 0x81, 0x80 | size)
        elif size < 0x10000:
            header = struct.pack("!BBH", 0x81, 0x80 | 126, size)
        else:
            header = struct.pack("!BBQ", 0x81, 0x80 | 127, size)
        mask = os.urandom(4)
        masked = bytes(byte ^ mask[index % 4] for index, byte in enumerate(payload))
        self.socket.sendall(header + mask + masked)

    def receive(self):
        """Reads once and yields the messages that are now complete.

        The end of the connection is raised after them, so that an "error" message sent
        just before the close is not lost.
        """
        chunk = self.socket.recv(65536)
        self._received += chunk
        while len(self._received) >= 2:
            first, second = self._received[:2]
            # Server frames are unmasked, so the second byte holds only the length.
            size, start = second & 0x7F, 2
            if size >= 126:
                start = 4 if size == 126 else 10
                if len(self._received) < start:
                    break
                size = int.from_bytes(self._received[2:start], "big")
            if len(self._received) < start + size:
                break
            payload = self._received[start:start + size]
            del self._received[:start + size]
            opcode = first & 0x0F
            if opcode == 0x8:  # close
                raise ConnectionError("the app closed the connection")
            if opcode == 0x1:  # text
                self._fragments = payload
            elif opcode == 0x0 and self._fragments is not None:  # continuation
                self._fragments += payload
            else:
                continue  # binary and control frames carry nothing this plugin asked for
            if first & 0x80:  # FIN: the last fragment
                text, self._fragments = self._fragments, None
                yield json.loads(text)
        if not chunk:
            raise ConnectionError("the app closed the connection")

    def close(self):
        self.socket.close()


class Link:
    """The protocol rules for one PluginLink connection. It holds no socket and reads no clock."""

    def __init__(self, send, view, on_key):
        self._send = send
        self._view = view
        self._on_key = on_key
        self.ready = False
        self.refused = None  # the code of an "error" message
        self.can_show = False
        self.session = "inactive"  # the display session: "inactive", "requesting" or "active"
        self.ask_at = None  # when the next displayStart is due
        self.ask_delay = FIRST_ASK_DELAY
        self.draw_at = 0.0  # when the tree is due, while the session is active

    def receive(self, message, now):
        op = message.get("op")
        if op == "helloAck":
            self._send({"op": "ready"})
            self.ready = True
            self.can_show = {"display", "view"} <= set(message.get("capabilities") or [])
            if self.can_show:
                self.ask_at = now
            else:
                print("this version of the app cannot show a component tree on the device")
        elif op == "ping":
            self._send({"op": "pong"})
        elif op == "shutdown":
            sys.exit(0)
        elif op == "error":
            self.refused = message.get("code")
            print("the app is closing the connection: %s: %s" % (self.refused, message.get("message")))
            if self.refused in ("unauthorized", "unsupportedVersion"):
                # The app starts a new process with a new token if it still wants this plugin.
                sys.exit(1)
        elif op == "displayStarted":
            self.session, self.ask_at, self.ask_delay = "active", None, FIRST_ASK_DELAY
            self.draw_at = now
        elif op == "displayStartDenied":
            self.session = "inactive"
            print("the screen is not available: %s" % message.get("reason"))
            self._ask_later(now)
        elif op == "displayStopped":
            self.session, self.ask_at = "inactive", None
            # After "switched" a request only earns "busy": displayAvailable announces that the
            # user selected this plugin again (sdk/docs/protocol.md, section "displayStopped").
            if message.get("reason") not in ("switched", "pluginRequested", "hostStopping"):
                self._ask_later(now)
        elif op == "displayAvailable":
            if self.can_show and self.session == "inactive":
                self.ask_at, self.ask_delay = now, FIRST_ASK_DELAY
        elif op == "displayFrameRejected":
            print("the app rejected the screen: %s" % message.get("reason"))
        elif op == "keyState":
            # A click counts on release, as in the official libraries.
            if not message["pressed"]:
                self._press("KEY%d" % message["key"], now)
        elif op == "joystickState":
            # "center" and "reset" need nothing: no held state is tracked here.
            direction = message.get("direction")
            if direction in ("up", "down", "left", "right"):
                self._press(direction.upper(), now)
        # Any other op comes from a newer app.

    def tick(self, now):
        """Sends what is due: the next displayStart, the tree, or neither."""
        if self.ask_at is not None and now >= self.ask_at:
            self._send({"op": "displayStart"})
            self.session, self.ask_at = "requesting", now + UNANSWERED_ASK_DELAY
        if self.session == "active" and now >= self.draw_at:
            self._send({"op": "displayView", "tree": _call_plugin(self._view)})
            # The device hides the picture 2 s after the last one, so an unchanged tree is
            # sent again (sdk/docs/protocol.md, section "displayView").
            self.draw_at = now + 1.0

    def _ask_later(self, now):
        self.ask_at = now + self.ask_delay
        self.ask_delay = min(self.ask_delay * 2, LONGEST_ASK_DELAY)

    def _press(self, key, now):
        _call_plugin(self._on_key, key)
        self.draw_at = now


def _call_plugin(function, *arguments):
    """Calls the code of the plugin itself, whose failures must end the process.

    run() takes an OSError for a lost connection, so one raised here is wrapped.
    """
    try:
        return function(*arguments)
    except OSError as error:
        raise RuntimeError("the plugin's own code raised %r" % error) from error


def serve(connection, link):
    """Feeds one link with messages and time until the connection fails."""
    heard_at = time.monotonic()
    while True:
        if select.select([connection.socket], [], [], WAIT_SLICE)[0]:
            heard_at = time.monotonic()
            for message in connection.receive():
                link.receive(message, heard_at)
        now = time.monotonic()
        if now - heard_at > SILENCE_LIMIT:
            raise ConnectionError("nothing from the app for %d s" % SILENCE_LIMIT)
        link.tick(now)


def _pause(seconds):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        time.sleep(WAIT_SLICE)


def run(view, on_key):
    """Runs the plugin until the app stops it.

    view() returns the component tree. on_key(key) receives "KEY1", "KEY2", "KEY3", "UP",
    "DOWN", "LEFT" or "RIGHT".
    """
    # A piped stdout is block-buffered: print would reach the Output tab late or never.
    sys.stdout.reconfigure(encoding="utf-8", errors="replace", line_buffering=True)
    # SIGBREAK exists only on Windows, where it is what Ctrl+Break raises.
    for name in ("SIGTERM", "SIGINT", "SIGBREAK"):
        if hasattr(signal, name):
            signal.signal(getattr(signal, name), lambda number, frame: sys.exit(0))
    url = os.environ.get("SLASHVIBE_PLUGIN_WS_URL")
    token = os.environ.get("SLASHVIBE_PLUGIN_TOKEN")
    if not url or not token:
        sys.exit("SLASHVIBE_PLUGIN_WS_URL or SLASHVIBE_PLUGIN_TOKEN is not set: "
                 "this plugin is started by the SlashVibe app")

    reconnect_delay, violations = FIRST_RECONNECT_DELAY, 0
    while True:
        connection = link = None
        try:
            connection = WebSocket(url)
            link = Link(connection.send, view, on_key)
            # hello is the first frame of every connection.
            connection.send({"op": "hello", "protocolVersion": 1, "token": token})
            serve(connection, link)
        except OSError as error:
            failure = error
        finally:
            if connection:
                connection.close()
        if link and link.ready:
            reconnect_delay = FIRST_RECONNECT_DELAY
        # A client that breaks the same rule on every connection would reconnect forever, as
        # each "ready" resets the delay (sdk/docs/implementing.md, section "Reconnect").
        violations = violations + 1 if link and link.refused == "invalidMessage" else 0
        if violations == VIOLATIONS_BEFORE_EXIT:
            sys.exit("%d protocol violations in a row; exiting" % violations)
        print("no connection to the app: %s; next attempt in %d s" % (failure, reconnect_delay))
        _pause(reconnect_delay)
        reconnect_delay = min(reconnect_delay * 2, LONGEST_RECONNECT_DELAY)

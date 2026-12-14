"""An agent CLI running in a pseudo-terminal: what every agent driver starts its program with."""

from __future__ import annotations

import fcntl
import os
import pathlib
import pty
import re
import select
import signal
import struct
import subprocess
import termios
import threading


class AgentStartError(RuntimeError):
    """An agent did not reach the state its driver typed it into, so no scenario step can follow. The message is the
    evidence: the run keeps going with its other scenarios, and this one is reported as failed."""


class AgentProcess:
    """An agent CLI in a pseudo-terminal. Its screen is kept as plain text for the failure report."""

    def __init__(self, command: list[str], environment: dict[str, str], work: pathlib.Path) -> None:
        self._screen = bytearray()
        self._master, slave = pty.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 120, 0, 0))

        def own_the_terminal() -> None:
            os.setsid()
            fcntl.ioctl(slave, termios.TIOCSCTTY, 0)

        # A session of its own, so the process group can be ended as a whole, with the pseudo-terminal as its
        # controlling terminal: `ps -o tty=` reports that terminal, and the app reads it to tell an agent's window
        # from a background process of the same name. The two calls allocate nothing, which is what a child between
        # fork and exec must not do while other threads run.
        self._process = subprocess.Popen(
            command, stdin=slave, stdout=slave, stderr=slave,
            env=environment, cwd=str(work), preexec_fn=own_the_terminal)
        os.close(slave)
        threading.Thread(target=self._drain, daemon=True).start()

    def _drain(self) -> None:
        while True:
            try:
                ready, _, _ = select.select([self._master], [], [], None)
                if not ready:
                    continue
                chunk = os.read(self._master, 65536)
            except OSError:
                # `stop()` closed the terminal while this thread waited on it.
                return
            if not chunk:
                return
            self._screen.extend(chunk)

    @property
    def pid(self) -> int:
        return self._process.pid

    def send(self, text: str) -> None:
        """Write raw bytes (such as terminal keys or Escape) to the agent's PTY."""
        os.write(self._master, text.encode("utf-8"))

    def raw(self) -> str:
        """The terminal stream as it was written, escape sequences included: what a TUI tells the terminal itself."""
        return self._screen.decode("utf-8", "replace")

    def screen(self) -> str:
        text = self._screen.decode("utf-8", "replace")
        text = re.sub(r"\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)", "", text)
        return re.sub(r"\x1b\[[0-9;?]*[a-zA-Z]|\x1b[()][A-Za-z0-9]|\x1b[=>78]", "", text)

    def screen_tail(self, size: int = 1500) -> str:
        """The end of the screen without its artwork. A TUI redraws animations and banners far more often than text, so
        the last stretch of the screen is usually only that."""
        return re.sub(r"[\u2800-\u28ff\s]{8,}", " ", self.screen()[-40000:])[-size:]

    def stop(self) -> None:
        if self._process.poll() is None:
            os.killpg(self._process.pid, signal.SIGTERM)
            try:
                self._process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                os.killpg(self._process.pid, signal.SIGKILL)
                self._process.wait(timeout=5)
        os.close(self._master)

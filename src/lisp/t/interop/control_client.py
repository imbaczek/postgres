"""One-shot control REPL calls from native fixtures and benchmark samplers.

The interactive Lisp client starts a fresh image per command. These drivers
need only a complete reply to a known form and must reserve images for the
servers. Keep the same quit handshake and reject incomplete replies.
"""
import socket
import sys
import time


class ControlClient:
    def __init__(self, path, timeout=15):
        self.address = path if isinstance(path, tuple) else str(path)
        self.timeout = timeout

    def control(self, expression, *, deadline=None, timeout=None):
        """Use one deadline through EOF. Never retry a possibly executed form."""
        if deadline is None:
            limit = self.timeout if timeout is None else timeout
            if limit:
                deadline = time.monotonic() + limit

        def remaining():
            if deadline is None:  # Zero disables PARKING_DRIVER_TIMEOUT.
                return None
            left = deadline - time.monotonic()
            if left <= 0:
                raise TimeoutError("control request timed out")
            return left

        family = socket.AF_INET if isinstance(self.address, tuple) else socket.AF_UNIX
        data = bytearray()
        try:
            with socket.socket(family) as client:
                client.settimeout(remaining())
                client.connect(self.address)
                client.settimeout(remaining())
                client.sendall((expression + "\n(quit)\n").encode())
                while True:
                    client.settimeout(remaining())
                    part = client.recv(65536)
                    if not part:
                        break
                    data.extend(part)
        except OSError as error:
            if hasattr(error, "add_note"):
                error.add_note(f"control socket {self.address!r}, reply tail {bytes(data[-2048:])!r}")
            raise
        reply = data.decode()
        if ";; error:" in reply or ";; read error:" in reply or not reply.endswith("\nbye\n"):
            raise ValueError(f"incomplete or failed control request: {reply!r}")
        return reply


def control_on_error(error, client, *expressions):
    """Give each diagnostic or cleanup request one second when a test is already failing.

    Both OwnedLisp and ControlClient accept timeout in seconds. Try cleanup
    even if reading the owners fails, and keep the original exception.
    """
    for expression in expressions:
        try:
            detail = client.control(expression, timeout=1)
        except Exception as failure:
            detail = f"{expression} failed: {failure!r}"
        if hasattr(error, "add_note"):
            error.add_note(detail)


def wait_for_reload(control, predicate="(parking-native-reloaded-p)"):
    """Poll a read-only predicate under one deadline across the full system recompile.

    Some reloads exceed the ordinary 30-second control timeout. Keep that
    limit for unrelated requests and allow 60 seconds for all reload probes.
    """
    deadline = time.monotonic() + 60
    expression = f"(if {predicate} :done :waiting)"
    while ":DONE" not in control(expression, deadline=deadline):
        time.sleep(0.025)


if __name__ == "__main__":
    path, timeout, expression = sys.argv[1:]
    sys.stdout.write(ControlClient(path, float(timeout)).control(expression))

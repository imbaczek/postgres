"""Hand an agent one view by pipe or a short-lived set of named views.

The trusted publisher supplies a projection from pg/agent-views. Pass
only the read end of the pipe or the client socket to the agent.
"""

from contextlib import contextmanager
import os
import resource
import signal
import socket
import sys


MAX_FRAMES = 16
MAX_REQUESTS = 16
MAX_SECONDS = 30
GRANTS_PER_ROLE = 2
MAX_SNAPSHOT = 2048
MAX_REPLY = 2048
MAX_COMMAND = 16
MAX_BOOTSTRAP = 4096
MAX_MEMORY = 64 * 1024**2
DENIED = b'{"error":"denied"}'
SCRIPT = os.path.abspath(__file__)


def _counter(value):
    return type(value) is int and 0 <= value < 2**53


def _condition(value):
    return value in ("none", "division", "unique", "cancel", "other")


def _optional_counter(value):
    return value is None or _counter(value)


# Column order follows the fixed, positional Lisp projection. Keep the
# operator's expected role independent of the tag inside the sample.
VIEWS = {
    "diagnostician": {
        "conditions": {"raised": _condition, "reported": _condition, "unwound": lambda x: type(x) is bool},
        "waits": {"relation_us": _counter, "xid_us": _counter},
    },
    "tuner": {
        "cpu": {"thread_us": _optional_counter},
        "access": {"vm_checks": _optional_counter, "heap_requests": _optional_counter,
                   "leaf_reads": _optional_counter},
    },
    "watcher": {
        "replay": {"mode": lambda x: x in ("primary", "recovery"),
                   "comparison": lambda x: x in ("n/a", "unknown", "level", "pending")},
    },
}

# Executing this file starts a disposable helper. Only the publisher
# needs a JSON parser, process creation and a pool of grant slots.
if __name__ != "__main__":
    import json
    import subprocess
    import threading

    SLOTS = {role: threading.BoundedSemaphore(GRANTS_PER_ROLE) for role in VIEWS}


def _encode(data):
    return json.dumps(data, separators=(",", ":"), allow_nan=False).encode("ascii")


def _rows(role, snapshot):
    """Check the entire projection before delivery. No pass-through fields."""
    if type(snapshot) is not str or len(snapshot) > MAX_SNAPSHOT or not snapshot.isascii():
        raise ValueError("invalid projection")
    try:
        data = json.loads(snapshot)
    except (ValueError, RecursionError):
        raise ValueError("invalid projection") from None
    checks = [validate for fields in VIEWS[role].values() for validate in fields.values()]
    if (type(data) is not list or len(data) != 2 or data[0] != role
            or type(data[1]) is not list or not 1 <= len(data[1]) <= MAX_FRAMES):
        raise ValueError("invalid projection")
    rows = data[1]
    for row in rows:
        if (type(row) is not list or len(row) != len(checks)
                or not all(validate(value) for validate, value in zip(checks, row))):
            raise ValueError("invalid projection")
    if role == "watcher":
        mode, comparison = rows[0]
        if len(rows) != 1 or (mode == "primary") != (comparison == "n/a"):
            raise ValueError("invalid projection")
    return rows


def _views(role, snapshot):
    rows = _rows(role, snapshot)
    views = VIEWS[role]
    answers = {"help": {"role": role, "views": list(views)}}
    start = 0
    for name, columns in views.items():
        end = start + len(columns)
        answers[name] = {"columns": list(columns), "rows": [row[start:end] for row in rows]}
        start = end
    return answers


@contextmanager
def _slot(role):
    """Reserve independent capacity for each role in this publisher."""
    if type(role) is not str or role not in SLOTS:
        raise ValueError("invalid projection")
    slots = SLOTS[role]
    if not slots.acquire(blocking=False):
        raise RuntimeError("no grant slots")
    try:
        yield
    finally:
        slots.release()


@contextmanager
def single_view(role, snapshot, name):
    """Deliver one named view as JSON through an already finished pipe.

    The operator chooses the view. Closing the writer before handoff makes
    a missing or slow reader irrelevant to the producer. No revocation or
    callback remains after delivery.
    """
    with _slot(role):
        views = _views(role, snapshot)
        if name not in VIEWS[role]:
            raise ValueError("invalid view")
        packet = _encode({"role": role, "view": name, **views[name]})
        if len(packet) > MAX_REPLY:
            raise ValueError("view too large")
        read_fd, write_fd = os.pipe()
        with os.fdopen(read_fd, "rb") as reader:
            with os.fdopen(write_fd, "wb") as writer:
                writer.write(packet)
            yield reader


def _limit(resource_id, maximum):
    """Only lower limits. Preserve a stricter soft or hard limit from the operator."""
    soft, hard = resource.getrlimit(resource_id)
    limit = min(value for value in (maximum, soft, hard) if value != resource.RLIM_INFINITY)
    resource.setrlimit(resource_id, (limit, limit))


def _serve(fd, seconds):
    """Read trusted data once from stdin. Agent packets are exact byte lookups."""
    _limit(resource.RLIMIT_CORE, 0)
    _limit(resource.RLIMIT_CPU, 1)
    _limit(resource.RLIMIT_AS, MAX_MEMORY)
    signal.signal(signal.SIGALRM, signal.SIG_DFL)
    signal.pthread_sigmask(signal.SIG_UNBLOCK, {signal.SIGALRM})
    signal.alarm(seconds)
    with sys.stdin.buffer as source:
        packet = source.read(MAX_BOOTSTRAP + 1)
    os.close(0)  # Closing Python's standard stream leaves its descriptor open.
    if len(packet) > MAX_BOOTSTRAP:
        return
    replies = dict(line.split(b" ", 1) for line in packet.splitlines())
    if any(len(reply) > MAX_REPLY for reply in replies.values()):
        return
    with socket.socket(fileno=fd) as peer:
        peer.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4096)
        _limit(resource.RLIMIT_NOFILE, 0)
        peer.send(b"ready")
        for _ in range(MAX_REQUESTS):
            # One extra byte keeps an oversized packet from matching a valid prefix.
            request = peer.recv(MAX_COMMAND + 1)
            if not request:
                return
            peer.send(replies.get(request, DENIED))


@contextmanager
def _helper(service, seconds):
    """Exec a fresh interpreter. Never fork an agent into the publisher's address space."""
    process = subprocess.Popen(
        [sys.executable, "-I", "-S", "-B", SCRIPT, str(service.fileno()), str(seconds)],
        stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        pass_fds=(service.fileno(),), cwd="/", env={}, start_new_session=True)
    service.close()
    try:
        yield process
    finally:
        if process.poll() is None:
            process.kill()
        process.wait()
        process.stdin.close()


@contextmanager
def grant(role, snapshot, *, seconds=15):
    """Yield the client socket and the operator's process handle.

    Only the socket descriptor goes to a separately isolated agent. Leaving
    this scope revokes further service, even for copies of that descriptor.
    Replies already queued or read cannot be recalled.
    """
    if type(seconds) is not int or not 1 <= seconds <= MAX_SECONDS:
        raise ValueError("invalid lifetime")
    with _slot(role):
        # Send each literal name and its finished JSON on one line. Names
        # contain no spaces and the JSON encoder escapes embedded newlines.
        packet = b"\n".join(name.encode("ascii") + b" " + _encode(reply)
                            for name, reply in _views(role, snapshot).items())
        if len(packet) > MAX_BOOTSTRAP:
            raise ValueError("projection too large")
        client, service = socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)
        with client, service, _helper(service, seconds) as worker:
            # One bounded write to a fresh Linux pipe. The agent has no handle
            # to this pipe and cannot supply a different bootstrap document.
            with worker.stdin as source:
                source.write(packet)
            client.settimeout(3)
            if client.recv(16) != b"ready":
                raise RuntimeError("helper did not start")
            client.settimeout(None)
            yield client, worker


if __name__ == "__main__":
    try:
        _serve(int(sys.argv[1]), int(sys.argv[2]))
    except (BrokenPipeError, ConnectionResetError):
        pass
    # The socket is closed and there is no buffered output to flush.
    # On a shared CPU, interpreter shutdown can keep the reader from
    # running for milliseconds after we send the final reply.
    os._exit(0)

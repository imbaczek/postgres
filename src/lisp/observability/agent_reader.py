"""Read named views from one operator-supplied Unix socket descriptor."""

import json
import socket
import sys


def read_view(channel, name):
    """Send one literal command. The service limits each response to 2 KiB."""
    channel.send(name.encode("ascii"))
    reply = channel.recv(2049)
    if not reply:
        raise EOFError("grant closed")
    if len(reply) > 2048:
        raise ValueError("oversized reply")
    return json.loads(reply)


if __name__ == "__main__":
    if sys.argv[1:] == ["--once"]:
        # A closed pipe has one document and no service on the other end.
        document = sys.stdin.buffer.read(2049)
        if len(document) > 2048:
            sys.exit("oversized view")
        print(json.dumps(json.loads(document)))
        sys.exit(0)
    if len(sys.argv) < 3:
        sys.exit("usage: agent_reader.py --once | FD help|VIEW ...")
    with socket.socket(fileno=int(sys.argv[1])) as channel:
        channel.settimeout(3)
        for command in sys.argv[2:]:
            print(json.dumps(read_view(channel, command)), flush=True)

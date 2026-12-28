"""Runs a client against a server that misbehaves in a way that a client in the same program cannot show.

Usage: server.py <mode> <client command...>, where the port replaces the argument PORT.
"""

import socket
import struct
import subprocess
import sys
import time

PATTERN = bytes(i % 251 for i in range(251 * 1024))


def check_pattern(data: bytes, offset: int) -> None:
    start = offset % 251
    if data != PATTERN[start : start + len(data)]:
        raise SystemExit(f"wrong data at {offset}")


def receive(connection: socket.socket, expected: int, delay: float) -> None:
    total = 0
    while data := connection.recv(65536):
        check_pattern(data, total)
        total += len(data)
        time.sleep(delay)
    if total != expected:
        raise SystemExit(f"received {total}, expected {expected}")


def reset(connection: socket.socket) -> None:
    connection.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
    connection.close()


mode = sys.argv[1]
server = socket.socket()
server.bind(("127.0.0.1", 0))
server.listen(1)
server.settimeout(30)
port = str(server.getsockname()[1])
client = subprocess.Popen([port if arg == "PORT" else arg for arg in sys.argv[2:]])
if mode != "noaccept":
    connection, _ = server.accept()
    connection.settimeout(30)
    if mode == "receive":
        receive(connection, 5_000_000, 0)
    elif mode == "receive-slowly":
        time.sleep(0.5)
        receive(connection, 5_000_000, 0.005)
    elif mode == "send":
        for offset in range(0, 8_000_000, 100_000):
            start = offset % 251
            connection.sendall(PATTERN[start : start + 100_000])
        connection.close()
    elif mode == "reset":
        connection.recv(1)
        reset(connection)
    elif mode == "send-reset":
        connection.recv(1)
        connection.sendall(b"data")
        time.sleep(0.5)
        reset(connection)
    else:
        raise SystemExit(f"unknown mode: {mode}")
sys.exit(client.wait(60))

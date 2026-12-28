import socket
import struct
import sys

mode = sys.argv[1]
port = int(sys.argv[2])

server = socket.socket()
server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
server.bind(("127.0.0.1", port))
server.listen(1)
if mode == "noaccept":
    import time

    time.sleep(3)
    server.close()
    raise SystemExit(0)

connection, _ = server.accept()

if mode == "receive":
    total = 0
    while True:
        data = connection.recv(65536)
        if not data:
            break
        total += len(data)
    if total != 5_000_000:
        raise SystemExit(f"received {total}, expected 5000000")
elif mode == "reset":
    if len(connection.recv(1)) != 1:
        raise SystemExit("reset handshake was not received")
    connection.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
else:
    raise SystemExit(f"unknown mode: {mode}")

connection.close()
server.close()

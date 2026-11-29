"""Loopback TFTP peer that can drop, duplicate and misroute specific packets."""

import socket
import struct
import sys
from pathlib import Path


BLOCK_SIZE = 512
RRQ, WRQ, DATA, ACK, ERROR = range(1, 6)
# Linux UAPI socket option and control message for a 64-bit timespec.
SO_TIMESTAMPNS_NEW = 64
KERNEL_TIMESPEC = struct.Struct("=qq")


def packet(opcode, number, data=b""):
    return struct.pack("!HH", opcode, number) + data


def udp_socket():
    endpoint = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    endpoint.bind(("127.0.0.1", 0))
    endpoint.settimeout(8)
    return endpoint


def receive(endpoint, client):
    data, address = endpoint.recvfrom(1024)
    assert address == client, (address, client)
    return data


def receive_timestamped(endpoint, client):
    data, control, _, address = endpoint.recvmsg(
        1024, socket.CMSG_SPACE(KERNEL_TIMESPEC.size)
    )
    assert address == client, (address, client)
    for level, kind, value in control:
        if (level, kind) == (socket.SOL_SOCKET, SO_TIMESTAMPNS_NEW):
            seconds, nanoseconds = KERNEL_TIMESPEC.unpack(value)
            return data, seconds * 1_000_000_000 + nanoseconds
    raise AssertionError("Missing kernel timestamp for TFTP DATA")


def send_data(endpoint, client, block, payload):
    endpoint.sendto(packet(DATA, block, payload), client)
    assert receive(endpoint, client) == packet(ACK, block), block


def download(endpoint, client, name, files):
    if name == "missing":
        endpoint.sendto(packet(ERROR, 1, b"File not found\x1b\0"), client)
        return
    if name in {"cancel", "timeout"}:
        send_data(endpoint, client, 1, b"x" * BLOCK_SIZE)
        if name == "cancel":
            (files / "cancel.ready").touch()
        return
    if name == "no-space":
        endpoint.sendto(packet(DATA, 1, b"contents"), client)
        reply = receive(endpoint, client)
        assert reply.startswith(packet(ERROR, 3)), reply
        (files / "error-received").touch()
        return

    contents = (files / name).read_bytes()
    for block, offset in enumerate(range(0, len(contents) + 1, BLOCK_SIZE), 1):
        payload = contents[offset : offset + BLOCK_SIZE]
        if name == "oversize" and offset + len(payload) == len(contents):
            endpoint.sendto(packet(DATA, block, payload), client)
            assert receive(endpoint, client).startswith(packet(ERROR, 3))
            return
        if name == "limit" and block == 2:
            # A duplicate must be ACKed again, but must not change the bytes.
            send_data(endpoint, client, 1, b"z" * BLOCK_SIZE)
            with udp_socket() as stray:
                stray.sendto(packet(DATA, 2, b"wrong transfer port"), client)
                assert receive(stray, client).startswith(packet(ERROR, 5))
        send_data(endpoint, client, block, payload)
    return block, payload


def upload(endpoint, client, name, files):
    endpoint.setsockopt(socket.SOL_SOCKET, SO_TIMESTAMPNS_NEW, 1)
    endpoint.sendto(packet(ACK, 0), client)
    block = 1
    received = bytearray()
    while True:
        data, arrived_ns = receive_timestamped(endpoint, client)
        assert data[:4] == packet(DATA, block), (name, block, data[:4])
        assert len(data) <= 4 + BLOCK_SIZE
        if name == "ram back" and block == 1 and len(data) == 4 + BLOCK_SIZE:
            # Drop ACK 1 and send a duplicate ACK 0. A retry must come from the timer.
            endpoint.sendto(packet(ACK, 0), client)
            retry, retried_ns = receive_timestamped(endpoint, client)
            assert retry == data
            # Both times mark packet arrival, even if Python was descheduled.
            elapsed_ns = retried_ns - arrived_ns
            assert elapsed_ns >= 500_000_000, f"Premature DATA retry after {elapsed_ns} ns"
        received.extend(data[4:])
        final = len(data) < 4 + BLOCK_SIZE
        if final:
            (files / name).write_bytes(received)
        endpoint.sendto(packet(ACK, block), client)
        if final:
            return
        block += 1


def main(files):
    dropped_hello = False
    recent = []
    with udp_socket() as listener, udp_socket() as first, udp_socket() as second:
        port_file = files / "port.new"
        port_file.write_text(str(listener.getsockname()[1]) + "\n")
        port_file.rename(files / "port")
        listener.settimeout(None)
        while True:
            request, client = listener.recvfrom(1024)
            (opcode,) = struct.unpack_from("!H", request)
            name, mode, end = request[2:].split(b"\0")
            assert mode == b"octet" and not end, request
            name = name.decode("ascii")
            if opcode == RRQ and name == "hello" and not dropped_hello:
                dropped_hello = True
                continue
            if opcode == RRQ and name in {"hello", "follow"}:
                transfer = first if name == "hello" else second
                block, payload = download(transfer, client, name, files)
                recent.append((transfer, client, block, payload))
                continue
            with udp_socket() as transfer:
                if opcode == RRQ:
                    assert name in {"limit", "oversize", "empty", "test data", "missing",
                                    "cancel", "timeout", "no-space"}
                    download(transfer, client, name, files)
                else:
                    assert opcode == WRQ and name in {"hello-back", "hello-edited-back", "follow-edited-back",
                                                      "limit-back", "ram-back", "ram back", "empty-back"}
                    if name == "hello-edited-back":
                        assert len(recent) == 2
                        # Both downloads have returned to the prompt. Replay the newer
                        # final DATA first, then check that the older ACK still exists.
                        for endpoint, address, block, payload in reversed(recent):
                            send_data(endpoint, address, block, payload)
                    upload(transfer, client, name, files)


if __name__ == "__main__":
    main(Path(sys.argv[1]))

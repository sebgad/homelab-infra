#!/usr/bin/env python3
"""arp-probe.py <interface> <own address> <address of a neighbour>

Asks the neighbour for its MAC address twice: with the own address as sender, and
with 0.0.0.0, like a machine that checks an address before it takes it. Prints
"own answered, foreign silent" when only the first question leaves the VM.
Changes nothing; for vm-address-filter.yml. Needs root.
"""
import socket
import struct
import sys
import time

interface, own, neighbour = sys.argv[1:]


def answered(sender):
    sock = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(0x0806))
    sock.bind((interface, 0x0806))
    mac = sock.getsockname()[4]
    question = (
        b"\xff" * 6 + mac + b"\x08\x06" + struct.pack("!HHBBH", 1, 0x0800, 6, 4, 1)
        + mac + socket.inet_aton(sender) + b"\0" * 6 + socket.inet_aton(neighbour)
    )
    for _ in range(3):
        sock.send(question)
        end = time.monotonic() + 1
        while (left := end - time.monotonic()) > 0:
            sock.settimeout(left)
            try:
                frame = sock.recv(64)
            except TimeoutError:
                break
            # A reply from the neighbour to the sender address asked with.
            if (frame[20:22] == b"\0\x02" and frame[28:32] == socket.inet_aton(neighbour)
                    and frame[38:42] == socket.inet_aton(sender)):
                return "answered"
    return "silent"


print(f"own {answered(own)}, foreign {answered('0.0.0.0')}")

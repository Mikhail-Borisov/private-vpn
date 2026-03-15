#!/usr/bin/env python3
"""Generate QUIC-like decoy init packets (I1-I5) for AmneziaWG 2.0.

Produces 5 packets mimicking a QUIC connection setup:
  I1: Initial ClientHello
  I2: Initial retransmission
  I3: Handshake
  I4-I5: Short header data

Output is ready to paste into an AmneziaWG config file.
"""

import os
import struct
import sys


def varint_2byte(value: int) -> bytes:
    """Encode a QUIC 2-byte variable-length integer."""
    return struct.pack(">H", 0x4000 | value)


def generate_ipackets(
    payload_sizes: tuple[int, ...] = (231, 180, 130, 110, 90),
) -> list[str]:
    dcid = os.urandom(8)

    # I1: QUIC v1 Initial
    i1 = bytes([0xC0, 0x00, 0x00, 0x00, 0x01])  # long header, version 1
    i1 += bytes([0x08]) + dcid                     # DCID
    i1 += bytes([0x00, 0x00])                      # SCID=0, Token=0
    p1 = os.urandom(payload_sizes[0])
    i1 += varint_2byte(1 + len(p1))                # Length (PN + payload)
    i1 += bytes([0x01]) + p1                       # PN=1

    # I2: Initial retransmission (same DCID)
    i2 = bytes([0xC0, 0x00, 0x00, 0x00, 0x01])
    i2 += bytes([0x08]) + dcid
    i2 += bytes([0x00, 0x00])
    p2 = os.urandom(payload_sizes[1])
    i2 += varint_2byte(1 + len(p2))
    i2 += bytes([0x02]) + p2                       # PN=2

    # I3: Handshake (type=10 → 0xE0)
    i3 = bytes([0xE0, 0x00, 0x00, 0x00, 0x01])
    i3 += bytes([0x08]) + dcid
    i3 += bytes([0x00])                             # SCID=0 (no token in Handshake)
    p3 = os.urandom(payload_sizes[2])
    i3 += varint_2byte(1 + len(p3))
    i3 += bytes([0x00]) + p3                       # PN=0

    # I4-I5: Short header data
    i4 = bytes([0x40]) + dcid + bytes([0x03]) + os.urandom(payload_sizes[3])
    i5 = bytes([0x40]) + dcid + bytes([0x04]) + os.urandom(payload_sizes[4])

    return [i1.hex(), i2.hex(), i3.hex(), i4.hex(), i5.hex()]


def main():
    packets = generate_ipackets()
    for i, pkt in enumerate(packets, 1):
        print(f"I{i} = <b 0x{pkt}>")


if __name__ == "__main__":
    main()

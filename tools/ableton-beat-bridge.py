#!/usr/bin/env python3
"""Relay the ableton-mcp Live control surface's read-only clock over loopback UDP."""
import argparse
import json
import math
import os
import socket
import struct
import sys
import time

LOOPBACK = "127.0.0.1"
REQUEST = b'{"jsonrpc":"2.0","id":1,"method":"read_set","params":{}}'


def read_clock(port):
    # Same 4-byte network-order framing as ableton-mcp. Live serves one call
    # per connection and reports position in quarter-note beats, not seconds.
    with socket.create_connection((LOOPBACK, port), timeout=1) as conn, conn.makefile("rb") as reply:
        conn.sendall(struct.pack("!I", len(REQUEST)) + REQUEST)
        size, = struct.unpack("!I", reply.read(4))
        if not 0 < size <= 4 * 1024 * 1024:
            raise ValueError("invalid Ableton_MCP frame length")
        payload = reply.read(size)
        if len(payload) != size:
            raise ValueError("incomplete Ableton_MCP frame")
        message = json.loads(payload)
        if message.get("jsonrpc") != "2.0" or message.get("id") != 1 or "error" in message:
            raise ValueError("read_set failed; check Live's Ableton_MCP control surface")
        state = message["result"]
        return (state["tempo"], state["current_song_time"],
                state["signature_numerator"] * 4 / state["signature_denominator"], state["is_playing"])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, default=41920, help="papertoy UDP port (default: 41920)")
    parser.add_argument("--mcp-port", type=int, default=os.getenv("ABLETON_MCP_PORT", "3360"))
    parser.add_argument("--demo-bpm", type=float, help="send a synthetic 4/4 clock instead of polling Live")
    args = parser.parse_args()
    if not (1024 <= args.port <= 65535 and 1 <= args.mcp_port <= 65535):
        parser.error("UDP port must be 1024..65535 and MCP port must be 1..65535")
    if args.demo_bpm is not None and not 20 <= args.demo_bpm <= 300:
        parser.error("--demo-bpm must be 20..300")
    start = time.monotonic_ns()
    failed = False
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as udp:
        while True:
            try:
                if args.demo_bpm is None:
                    bpm, beat, quantum, playing = read_clock(args.mcp_port)
                    now, source = time.monotonic_ns(), "ableton"
                else:
                    now, source = time.monotonic_ns(), "demo"
                    bpm = args.demo_bpm
                    beat, quantum, playing = (now - start) / 1e9 * bpm / 60, 4, True
                if not (20 <= bpm <= 300 and math.isfinite(beat) and beat >= 0 and 1 <= quantum <= 16 and type(playing) is bool):
                    raise ValueError("transport state outside PAPERBEAT/1 bounds")
                udp.sendto(f"PAPERBEAT/1 {bpm:.12g} {beat:.12g} {quantum:.12g} {int(playing)} {now} {source}".encode(), (LOOPBACK, args.port))
                failed = False
                time.sleep(0.1)
            except (OSError, ValueError, TypeError, AttributeError, KeyError, ZeroDivisionError, struct.error) as exc:
                if not failed:
                    print(f"Beat bridge: {exc}; retrying", file=sys.stderr, flush=True)
                failed = True
                time.sleep(1)


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        pass
